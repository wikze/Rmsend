use crate::crypto::channel::{decrypt_channel_text, derive_channel_keys, encrypt_channel_text};
use crate::webrtc::signaling::{
    ChannelMessageKind, ClientInfo, ClientInfoWithoutId, SignalingConnection, WsClientMessage,
    WsServerIceCandidateMessage, WsServerMessage, WsServerRelayTextMessage, WsServerSdpMessage,
};
use anyhow::{anyhow, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;

#[cfg(feature = "webrtc-signaling")]
use {
    futures_util::{SinkExt, StreamExt},
    std::collections::HashMap,
    std::sync::Arc,
    std::time::{Duration, Instant},
    tokio::sync::{mpsc, Mutex},
    tokio_tungstenite::connect_async,
    tungstenite::http::HeaderValue,
    tungstenite::{Bytes, Message},
};

/// Default public MQTT-over-WSS brokers used for zero-server signaling failover.
/// Brokers only ever see opaque hashed topic IDs and ChaCha20-Poly1305 ciphertext.
pub const DEFAULT_PUBLIC_MQTT_BROKERS: &[&str] = &[
    "wss://broker.emqx.io:8084/mqtt",
    "wss://broker.hivemq.com:8884/mqtt",
];

#[cfg(feature = "webrtc-signaling")]
const MQTT_KEEPALIVE_SECS: u16 = 30;
#[cfg(feature = "webrtc-signaling")]
const PRESENCE_INTERVAL_SECS: u64 = 25;
#[cfg(feature = "webrtc-signaling")]
const PEER_TIMEOUT_SECS: u64 = 75;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct EncryptedMqttEnvelope {
    n: String,
    p: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "t", rename_all = "snake_case")]
enum MqttRoomFrame {
    Hello {
        peer: ClientInfo,
        #[serde(skip_serializing_if = "Option::is_none")]
        reply_to: Option<Uuid>,
    },
    Update {
        peer: ClientInfo,
    },
    Leave {
        peer_id: Uuid,
    },
    Offer {
        from: ClientInfo,
        target: Uuid,
        session_id: String,
        sdp: String,
    },
    Answer {
        from: ClientInfo,
        target: Uuid,
        session_id: String,
        sdp: String,
    },
    Candidate {
        from: Uuid,
        target: Uuid,
        session_id: String,
        candidate: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        sdp_mid: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        sdp_mline_index: Option<u16>,
    },
    RelayText {
        from: ClientInfo,
        #[serde(skip_serializing_if = "Option::is_none")]
        target: Option<Uuid>,
        message_id: Uuid,
        kind: ChannelMessageKind,
        encrypted: bool,
        nonce: String,
        payload: String,
        created_at: u64,
    },
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn derive_mqtt_topic(channel_id: &str, password: &str) -> (String, String) {
    let digest = Sha256::digest(format!("rmsend-mqtt-topic:v1:{}:{}", channel_id.trim(), password).as_bytes());
    let topic_hash = hex_lower(&digest);
    (format!("rmsend/v1/{topic_hash}"), topic_hash)
}

fn encode_remaining_length(mut len: usize, out: &mut Vec<u8>) {
    loop {
        let mut byte = (len % 128) as u8;
        len /= 128;
        if len > 0 {
            byte |= 0x80;
        }
        out.push(byte);
        if len == 0 {
            break;
        }
    }
}

fn encode_mqtt_string(s: &str, out: &mut Vec<u8>) {
    let bytes = s.as_bytes();
    out.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
    out.extend_from_slice(bytes);
}

fn encode_connect(client_id: &str, keep_alive: u16) -> Vec<u8> {
    let mut body = Vec::with_capacity(16 + client_id.len());
    encode_mqtt_string("MQTT", &mut body);
    body.push(4); // MQTT 3.1.1
    body.push(0x02); // Clean Session
    body.extend_from_slice(&keep_alive.to_be_bytes());
    encode_mqtt_string(client_id, &mut body);

    let mut packet = Vec::with_capacity(5 + body.len());
    packet.push(0x10);
    encode_remaining_length(body.len(), &mut packet);
    packet.extend_from_slice(&body);
    packet
}

fn encode_subscribe(packet_id: u16, topic: &str) -> Vec<u8> {
    let mut body = Vec::with_capacity(5 + topic.len());
    body.extend_from_slice(&packet_id.to_be_bytes());
    encode_mqtt_string(topic, &mut body);
    body.push(0x00); // QoS 0

    let mut packet = Vec::with_capacity(5 + body.len());
    packet.push(0x82);
    encode_remaining_length(body.len(), &mut packet);
    packet.extend_from_slice(&body);
    packet
}

fn encode_publish(topic: &str, payload: &[u8]) -> Vec<u8> {
    let mut body = Vec::with_capacity(2 + topic.len() + payload.len());
    encode_mqtt_string(topic, &mut body);
    body.extend_from_slice(payload);

    let mut packet = Vec::with_capacity(5 + body.len());
    packet.push(0x30); // QoS 0, retain=false
    encode_remaining_length(body.len(), &mut packet);
    packet.extend_from_slice(&body);
    packet
}

#[cfg(feature = "webrtc-signaling")]
fn encode_pingreq() -> Vec<u8> {
    vec![0xC0, 0x00]
}

#[cfg(feature = "webrtc-signaling")]
fn encode_disconnect() -> Vec<u8> {
    vec![0xE0, 0x00]
}

#[derive(Debug, PartialEq, Eq)]
enum MqttPacket {
    ConnAck(u8),
    SubAck(u16),
    Publish { topic: String, payload: Vec<u8> },
    PingResp,
    Other,
}

#[derive(Default)]
struct MqttDecoder {
    buf: Vec<u8>,
}

impl MqttDecoder {
    fn push(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
    }

    fn next_packet(&mut self) -> Result<Option<MqttPacket>> {
        if self.buf.len() < 2 {
            return Ok(None);
        }
        let header = self.buf[0];
        let mut multiplier = 1usize;
        let mut remaining_len = 0usize;
        let mut idx = 1usize;
        loop {
            if idx >= self.buf.len() {
                return Ok(None);
            }
            let encoded = self.buf[idx];
            idx += 1;
            remaining_len += ((encoded & 0x7F) as usize) * multiplier;
            if (encoded & 0x80) == 0 {
                break;
            }
            multiplier *= 128;
            if multiplier > 128 * 128 * 128 {
                return Err(anyhow!("Malformed MQTT remaining length"));
            }
        }

        let total_len = idx + remaining_len;
        if self.buf.len() < total_len {
            return Ok(None);
        }

        let body = self.buf[idx..total_len].to_vec();
        self.buf.drain(..total_len);

        let packet_type = header >> 4;
        let packet = match packet_type {
            2 => {
                if body.len() < 2 {
                    return Err(anyhow!("Truncated CONNACK"));
                }
                MqttPacket::ConnAck(body[1])
            }
            3 => {
                if body.len() < 2 {
                    return Err(anyhow!("Truncated PUBLISH"));
                }
                let topic_len = u16::from_be_bytes([body[0], body[1]]) as usize;
                let mut pos = 2 + topic_len;
                if body.len() < pos {
                    return Err(anyhow!("Truncated PUBLISH topic"));
                }
                let topic = String::from_utf8_lossy(&body[2..pos]).into_owned();
                let qos = (header >> 1) & 0x03;
                if qos > 0 {
                    if body.len() < pos + 2 {
                        return Err(anyhow!("Truncated PUBLISH packet id"));
                    }
                    pos += 2;
                }
                MqttPacket::Publish {
                    topic,
                    payload: body[pos..].to_vec(),
                }
            }
            9 => {
                if body.len() < 2 {
                    return Err(anyhow!("Truncated SUBACK"));
                }
                MqttPacket::SubAck(u16::from_be_bytes([body[0], body[1]]))
            }
            13 => MqttPacket::PingResp,
            _ => MqttPacket::Other,
        };
        Ok(Some(packet))
    }
}

fn seal_frame(e2e_key: &[u8; 32], topic_hash: &str, frame: &MqttRoomFrame) -> Result<Vec<u8>> {
    let json = serde_json::to_string(frame)?;
    let (nonce, payload) = encrypt_channel_text(e2e_key, topic_hash, &json)?;
    Ok(serde_json::to_vec(&EncryptedMqttEnvelope { n: nonce, p: payload })?)
}

fn open_frame(e2e_key: &[u8; 32], topic_hash: &str, bytes: &[u8]) -> Option<MqttRoomFrame> {
    let env: EncryptedMqttEnvelope = serde_json::from_slice(bytes).ok()?;
    let json = decrypt_channel_text(e2e_key, topic_hash, &env.n, &env.p).ok()?;
    serde_json::from_str(&json).ok()
}

#[cfg(any(feature = "webrtc-signaling", test))]
fn register_mqtt_peer(
    known_peers: &mut std::collections::HashMap<Uuid, std::time::Instant>,
    token_to_peer_id: &mut std::collections::HashMap<String, Uuid>,
    peer_id: Uuid,
    token: &str,
    now: std::time::Instant,
) -> (Option<Uuid>, bool) {
    let mut replaced_peer_id = None;
    if !token.is_empty() {
        if let Some(old_id) = token_to_peer_id.insert(token.to_string(), peer_id) {
            if old_id != peer_id {
                known_peers.remove(&old_id);
                replaced_peer_id = Some(old_id);
            }
        }
    }
    let is_new = known_peers.insert(peer_id, now).is_none();
    (replaced_peer_id, is_new)
}

#[cfg(any(feature = "webrtc-signaling", test))]
fn remove_mqtt_peer(
    known_peers: &mut std::collections::HashMap<Uuid, std::time::Instant>,
    token_to_peer_id: &mut std::collections::HashMap<String, Uuid>,
    peer_id: Uuid,
) -> bool {
    token_to_peer_id.retain(|_, v| *v != peer_id);
    known_peers.remove(&peer_id).is_some()
}

#[cfg(feature = "webrtc-signaling")]
pub async fn connect_mqtt_signaling(
    broker_urls: &[String],
    info: &ClientInfoWithoutId,
    channel_id: &str,
    password: &str,
) -> Result<SignalingConnection> {
    let channel_id = channel_id.trim();
    if channel_id.is_empty() {
        return Err(anyhow!("频道 ID 不能为空"));
    }
    if password.is_empty() {
        return Err(anyhow!("免服务器模式必须设置频道密码以保障端到端加密"));
    }

    let keys = derive_channel_keys(channel_id, password);
    let (topic, topic_hash) = derive_mqtt_topic(channel_id, password);

    let mut candidates: Vec<String> = Vec::new();
    for raw in broker_urls {
        let trimmed = raw.trim();
        if !trimmed.is_empty() && !candidates.iter().any(|c| c == trimmed) {
            candidates.push(trimmed.to_string());
        }
    }
    for &default_url in DEFAULT_PUBLIC_MQTT_BROKERS {
        if !candidates.iter().any(|c| c == default_url) {
            candidates.push(default_url.to_string());
        }
    }

    let mut connected = None;
    let mut last_err = None;
    for broker_url in &candidates {
        match tokio::time::timeout(
            Duration::from_secs(8),
            connect_and_subscribe_mqtt(broker_url, &topic),
        )
        .await
        {
            Ok(Ok((ws_stream, decoder))) => {
                tracing::info!("Connected to public MQTT signaling broker: {broker_url}");
                connected = Some((ws_stream, decoder));
                break;
            }
            Ok(Err(e)) => {
                tracing::warn!("MQTT broker {broker_url} failed: {e}");
                last_err = Some(e);
            }
            Err(_) => {
                tracing::warn!("MQTT broker {broker_url} timed out");
                last_err = Some(anyhow!("连接超时"));
            }
        }
    }

    let (ws_stream, mut decoder) = connected.ok_or_else(|| {
        last_err.unwrap_or_else(|| anyhow!("所有公共信令节点均不可用，请检查网络或切换自建服务器"))
    })?;

    let peer_id = Uuid::new_v4();
    let initial_client = ClientInfo::from(info.clone(), peer_id);
    let own_client = Arc::new(Mutex::new(initial_client.clone()));

    let (send_tx, mut send_rx) = mpsc::channel::<WsClientMessage>(128);
    let (recv_tx, recv_rx) = mpsc::channel::<WsServerMessage>(128);
    let (internal_pub_tx, mut internal_pub_rx) = mpsc::channel::<MqttRoomFrame>(16);

    let _ = recv_tx
        .send(WsServerMessage::Hello {
            client: initial_client.clone(),
            peers: Vec::new(),
        })
        .await;

    let (mut ws_write, mut ws_read) = ws_stream.split();

    // Writer task: publishes encrypted frames + keepalive PINGREQ + periodic Hello heartbeat.
    tokio::spawn({
        let own_client = own_client.clone();
        let topic = topic.clone();
        let topic_hash = topic_hash.clone();
        let e2e_key = keys.e2e_key;
        async move {
            let publish_frame = |frame: &MqttRoomFrame| -> Option<Message> {
                let sealed = seal_frame(&e2e_key, &topic_hash, frame).ok()?;
                let packet = encode_publish(&topic, &sealed);
                Some(Message::Binary(Bytes::from(packet)))
            };

            let initial_hello = MqttRoomFrame::Hello {
                peer: own_client.lock().await.clone(),
                reply_to: None,
            };
            if let Some(msg) = publish_frame(&initial_hello) {
                if ws_write.send(msg).await.is_err() {
                    return;
                }
            }

            let mut interval = tokio::time::interval(Duration::from_secs(PRESENCE_INTERVAL_SECS));
            interval.tick().await;

            loop {
                tokio::select! {
                    maybe_out = send_rx.recv() => {
                        let Some(out_msg) = maybe_out else {
                            let leave = MqttRoomFrame::Leave { peer_id };
                            if let Some(msg) = publish_frame(&leave) {
                                let _ = ws_write.send(msg).await;
                            }
                            let _ = ws_write.send(Message::Binary(Bytes::from(encode_disconnect()))).await;
                            break;
                        };

                        let frame = match out_msg {
                            WsClientMessage::Update { info } => {
                                let updated = ClientInfo::from(info, peer_id);
                                *own_client.lock().await = updated.clone();
                                MqttRoomFrame::Update { peer: updated }
                            }
                            WsClientMessage::Offer(sdp) => MqttRoomFrame::Offer {
                                from: own_client.lock().await.clone(),
                                target: sdp.target,
                                session_id: sdp.session_id,
                                sdp: sdp.sdp,
                            },
                            WsClientMessage::Answer(sdp) => MqttRoomFrame::Answer {
                                from: own_client.lock().await.clone(),
                                target: sdp.target,
                                session_id: sdp.session_id,
                                sdp: sdp.sdp,
                            },
                            WsClientMessage::Candidate(c) => MqttRoomFrame::Candidate {
                                from: peer_id,
                                target: c.target,
                                session_id: c.session_id,
                                candidate: c.candidate,
                                sdp_mid: c.sdp_mid,
                                sdp_mline_index: c.sdp_mline_index,
                            },
                            WsClientMessage::RelayText(relay) => MqttRoomFrame::RelayText {
                                from: own_client.lock().await.clone(),
                                target: relay.target,
                                message_id: relay.message_id,
                                kind: relay.kind,
                                encrypted: relay.encrypted,
                                nonce: relay.nonce,
                                payload: relay.payload,
                                created_at: relay.created_at,
                            },
                        };

                        if let Some(msg) = publish_frame(&frame) {
                            if ws_write.send(msg).await.is_err() {
                                break;
                            }
                        }
                    }
                    maybe_internal = internal_pub_rx.recv() => {
                        let Some(frame) = maybe_internal else { break; };
                        if let Some(msg) = publish_frame(&frame) {
                            if ws_write.send(msg).await.is_err() {
                                break;
                            }
                        }
                    }
                    _ = interval.tick() => {
                        if ws_write.send(Message::Binary(Bytes::from(encode_pingreq()))).await.is_err() {
                            break;
                        }
                        let hello = MqttRoomFrame::Hello {
                            peer: own_client.lock().await.clone(),
                            reply_to: None,
                        };
                        if let Some(msg) = publish_frame(&hello) {
                            if ws_write.send(msg).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
        }
    });

    // Reader task: decrypts incoming PUBLISH frames and maintains peer presence.
    tokio::spawn({
        let own_client = own_client.clone();
        let e2e_key = keys.e2e_key;
        async move {
            let mut known_peers: HashMap<Uuid, Instant> = HashMap::new();
            let mut token_to_peer_id: HashMap<String, Uuid> = HashMap::new();
            let mut prune_tick = tokio::time::interval(Duration::from_secs(15));
            prune_tick.tick().await;

            loop {
                tokio::select! {
                    maybe_ws = ws_read.next() => {
                        let Some(Ok(ws_msg)) = maybe_ws else { break; };
                        let raw_bytes = match ws_msg {
                            Message::Binary(b) => b,
                            Message::Close(_) => break,
                            _ => continue,
                        };
                        decoder.push(&raw_bytes);
                        while let Ok(Some(packet)) = decoder.next_packet() {
                            let MqttPacket::Publish { topic: pkt_topic, payload } = packet else {
                                continue;
                            };
                            if pkt_topic != topic {
                                continue;
                            }
                            let Some(frame) = open_frame(&e2e_key, &topic_hash, &payload) else {
                                continue;
                            };

                            match frame {
                                MqttRoomFrame::Hello { peer, reply_to } => {
                                    if peer.id == peer_id {
                                        continue;
                                    }
                                    if let Some(target_id) = reply_to {
                                        if target_id != peer_id {
                                            continue;
                                        }
                                    } else {
                                        let self_info = own_client.lock().await.clone();
                                        let _ = internal_pub_tx.try_send(MqttRoomFrame::Hello {
                                            peer: self_info,
                                            reply_to: Some(peer.id),
                                        });
                                    }
                                    let (replaced_id, is_new) = register_mqtt_peer(
                                        &mut known_peers,
                                        &mut token_to_peer_id,
                                        peer.id,
                                        &peer.token,
                                        Instant::now(),
                                    );
                                    if let Some(old_id) = replaced_id {
                                        if recv_tx.send(WsServerMessage::Left { peer_id: old_id }).await.is_err() {
                                            return;
                                        }
                                    }
                                    let event = if is_new {
                                        WsServerMessage::Join { peer }
                                    } else {
                                        WsServerMessage::Update { peer }
                                    };
                                    if recv_tx.send(event).await.is_err() {
                                        return;
                                    }
                                }
                                MqttRoomFrame::Update { peer } => {
                                    if peer.id == peer_id {
                                        continue;
                                    }
                                    let (replaced_id, _) = register_mqtt_peer(
                                        &mut known_peers,
                                        &mut token_to_peer_id,
                                        peer.id,
                                        &peer.token,
                                        Instant::now(),
                                    );
                                    if let Some(old_id) = replaced_id {
                                        if recv_tx.send(WsServerMessage::Left { peer_id: old_id }).await.is_err() {
                                            return;
                                        }
                                    }
                                    if recv_tx.send(WsServerMessage::Update { peer }).await.is_err() {
                                        return;
                                    }
                                }
                                MqttRoomFrame::Leave { peer_id: leaving } => {
                                    if leaving == peer_id {
                                        continue;
                                    }
                                    if remove_mqtt_peer(&mut known_peers, &mut token_to_peer_id, leaving)
                                        && recv_tx.send(WsServerMessage::Left { peer_id: leaving }).await.is_err()
                                    {
                                        return;
                                    }
                                }
                                MqttRoomFrame::Offer { from, target, session_id, sdp } => {
                                    if target != peer_id || from.id == peer_id {
                                        continue;
                                    }
                                    let (replaced_id, _) = register_mqtt_peer(
                                        &mut known_peers,
                                        &mut token_to_peer_id,
                                        from.id,
                                        &from.token,
                                        Instant::now(),
                                    );
                                    if let Some(old_id) = replaced_id {
                                        if recv_tx.send(WsServerMessage::Left { peer_id: old_id }).await.is_err() {
                                            return;
                                        }
                                    }
                                    let msg = WsServerMessage::Offer(WsServerSdpMessage {
                                        peer: from,
                                        session_id,
                                        sdp,
                                    });
                                    if recv_tx.send(msg).await.is_err() {
                                        return;
                                    }
                                }
                                MqttRoomFrame::Answer { from, target, session_id, sdp } => {
                                    if target != peer_id || from.id == peer_id {
                                        continue;
                                    }
                                    let (replaced_id, _) = register_mqtt_peer(
                                        &mut known_peers,
                                        &mut token_to_peer_id,
                                        from.id,
                                        &from.token,
                                        Instant::now(),
                                    );
                                    if let Some(old_id) = replaced_id {
                                        if recv_tx.send(WsServerMessage::Left { peer_id: old_id }).await.is_err() {
                                            return;
                                        }
                                    }
                                    let msg = WsServerMessage::Answer(WsServerSdpMessage {
                                        peer: from,
                                        session_id,
                                        sdp,
                                    });
                                    if recv_tx.send(msg).await.is_err() {
                                        return;
                                    }
                                }
                                MqttRoomFrame::Candidate {
                                    from,
                                    target,
                                    session_id,
                                    candidate,
                                    sdp_mid,
                                    sdp_mline_index,
                                } => {
                                    if target != peer_id || from == peer_id {
                                        continue;
                                    }
                                    let msg =
                                        WsServerMessage::Candidate(WsServerIceCandidateMessage {
                                            peer_id: from,
                                            session_id,
                                            candidate,
                                            sdp_mid,
                                            sdp_mline_index,
                                        });
                                    if recv_tx.send(msg).await.is_err() {
                                        return;
                                    }
                                }
                                MqttRoomFrame::RelayText {
                                    from,
                                    target,
                                    message_id,
                                    kind,
                                    encrypted,
                                    nonce,
                                    payload,
                                    created_at,
                                } => {
                                    if from.id == peer_id {
                                        continue;
                                    }
                                    if let Some(t) = target {
                                        if t != peer_id {
                                            continue;
                                        }
                                    }
                                    let (replaced_id, _) = register_mqtt_peer(
                                        &mut known_peers,
                                        &mut token_to_peer_id,
                                        from.id,
                                        &from.token,
                                        Instant::now(),
                                    );
                                    if let Some(old_id) = replaced_id {
                                        if recv_tx.send(WsServerMessage::Left { peer_id: old_id }).await.is_err() {
                                            return;
                                        }
                                    }
                                    let msg = WsServerMessage::RelayText(WsServerRelayTextMessage {
                                        message_id,
                                        sender: from,
                                        kind,
                                        encrypted,
                                        nonce,
                                        payload,
                                        created_at,
                                        offline: false,
                                    });
                                    if recv_tx.send(msg).await.is_err() {
                                        return;
                                    }
                                }
                            }
                        }
                    }
                    _ = prune_tick.tick() => {
                        let now = Instant::now();
                        let expired: Vec<Uuid> = known_peers
                            .iter()
                            .filter(|(_, last)| now.duration_since(**last) > Duration::from_secs(PEER_TIMEOUT_SECS))
                            .map(|(id, _)| *id)
                            .collect();
                        for id in expired {
                            remove_mqtt_peer(&mut known_peers, &mut token_to_peer_id, id);
                            if recv_tx.send(WsServerMessage::Left { peer_id: id }).await.is_err() {
                                return;
                            }
                        }
                    }
                }
            }
        }
    });

    Ok(SignalingConnection {
        client: initial_client,
        tx: send_tx,
        rx: recv_rx,
    })
}

#[cfg(feature = "webrtc-signaling")]
async fn connect_and_subscribe_mqtt(
    broker_url: &str,
    topic: &str,
) -> Result<(
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
    MqttDecoder,
)> {
    let mut request = tungstenite::client::IntoClientRequest::into_client_request(broker_url)?;
    request
        .headers_mut()
        .insert("Sec-WebSocket-Protocol", HeaderValue::from_static("mqtt"));

    let (mut ws_stream, _) = connect_async(request).await?;
    let short_id = &Uuid::new_v4().simple().to_string()[..12];
    let client_id = format!("rmsend-{short_id}");

    ws_stream
        .send(Message::Binary(Bytes::from(encode_connect(
            &client_id,
            MQTT_KEEPALIVE_SECS,
        ))))
        .await?;

    let mut decoder = MqttDecoder::default();
    let mut connack_ok = false;
    while !connack_ok {
        let Some(Ok(Message::Binary(bytes))) = ws_stream.next().await else {
            return Err(anyhow!("MQTT broker closed before CONNACK"));
        };
        decoder.push(&bytes);
        while let Some(packet) = decoder.next_packet()? {
            if let MqttPacket::ConnAck(code) = packet {
                if code != 0 {
                    return Err(anyhow!("MQTT CONNACK rejected with code {code}"));
                }
                connack_ok = true;
                break;
            }
        }
    }

    ws_stream
        .send(Message::Binary(Bytes::from(encode_subscribe(1, topic))))
        .await?;

    let mut suback_ok = false;
    while !suback_ok {
        let Some(Ok(Message::Binary(bytes))) = ws_stream.next().await else {
            return Err(anyhow!("MQTT broker closed before SUBACK"));
        };
        decoder.push(&bytes);
        while let Some(packet) = decoder.next_packet()? {
            if let MqttPacket::SubAck(pid) = packet {
                if pid == 1 {
                    suback_ok = true;
                    break;
                }
            }
        }
    }

    Ok((ws_stream, decoder))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mqtt_codec_round_trip_connect_subscribe_publish_and_fragmented_decode() {
        let conn = encode_connect("rmsend-test", 30);
        assert_eq!(conn[0], 0x10);

        let sub = encode_subscribe(7, "rmsend/v1/abc");
        assert_eq!(sub[0], 0x82);

        let pub_pkt = encode_publish("rmsend/v1/abc", b"{\"n\":\"1\",\"p\":\"2\"}");
        let connack = [0x20, 0x02, 0x00, 0x00];
        let suback = [0x90, 0x03, 0x00, 0x07, 0x00];

        let mut decoder = MqttDecoder::default();
        decoder.push(&connack[..1]);
        assert_eq!(decoder.next_packet().unwrap(), None);
        decoder.push(&connack[1..]);
        assert_eq!(decoder.next_packet().unwrap(), Some(MqttPacket::ConnAck(0)));

        decoder.push(&suback);
        decoder.push(&pub_pkt[..5]);
        assert_eq!(decoder.next_packet().unwrap(), Some(MqttPacket::SubAck(7)));
        assert_eq!(decoder.next_packet().unwrap(), None);

        decoder.push(&pub_pkt[5..]);
        assert_eq!(
            decoder.next_packet().unwrap(),
            Some(MqttPacket::Publish {
                topic: "rmsend/v1/abc".to_string(),
                payload: b"{\"n\":\"1\",\"p\":\"2\"}".to_vec(),
            })
        );
    }

    #[test]
    fn mqtt_peer_replacement_clears_old_id_for_same_token() {
        let mut known_peers = std::collections::HashMap::new();
        let mut token_to_peer_id = std::collections::HashMap::new();
        let now = std::time::Instant::now();
        let old_id = Uuid::new_v4();
        let new_id = Uuid::new_v4();

        let (replaced1, is_new1) =
            register_mqtt_peer(&mut known_peers, &mut token_to_peer_id, old_id, "fp-a", now);
        assert_eq!(replaced1, None);
        assert!(is_new1);

        // Same peer_id heartbeat is not new and does not replace anything.
        let (replaced2, is_new2) =
            register_mqtt_peer(&mut known_peers, &mut token_to_peer_id, old_id, "fp-a", now);
        assert_eq!(replaced2, None);
        assert!(!is_new2);

        // Reconnect with same token and new peer_id immediately evicts old_id.
        let (replaced3, is_new3) =
            register_mqtt_peer(&mut known_peers, &mut token_to_peer_id, new_id, "fp-a", now);
        assert_eq!(replaced3, Some(old_id));
        assert!(is_new3);
        assert!(!known_peers.contains_key(&old_id));
        assert!(known_peers.contains_key(&new_id));
        assert_eq!(token_to_peer_id.get("fp-a"), Some(&new_id));

        // Leave removes both maps cleanly.
        assert!(remove_mqtt_peer(&mut known_peers, &mut token_to_peer_id, new_id));
        assert!(!known_peers.contains_key(&new_id));
        assert!(!token_to_peer_id.contains_key("fp-a"));
    }

    #[test]
    fn mqtt_topic_is_opaque_and_envelope_round_trips() {
        let (topic, topic_hash) = derive_mqtt_topic("secret-room", "strong-pw");
        assert!(topic.starts_with("rmsend/v1/"));
        assert!(!topic.contains("secret-room"));
        assert!(!topic.contains("strong-pw"));

        let keys = derive_channel_keys("secret-room", "strong-pw");
        let frame = MqttRoomFrame::Hello {
            peer: ClientInfo {
                id: Uuid::nil(),
                alias: "Phone".to_string(),
                version: "2.3".to_string(),
                device_model: None,
                device_type: None,
                token: "fp-1".to_string(),
            },
            reply_to: None,
        };
        let sealed = seal_frame(&keys.e2e_key, &topic_hash, &frame).unwrap();
        let opened = open_frame(&keys.e2e_key, &topic_hash, &sealed).unwrap();
        match opened {
            MqttRoomFrame::Hello { peer, .. } => assert_eq!(peer.alias, "Phone"),
            _ => panic!("expected Hello frame"),
        }

        let wrong_keys = derive_channel_keys("secret-room", "wrong-pw");
        assert!(open_frame(&wrong_keys.e2e_key, &topic_hash, &sealed).is_none());
    }
}
