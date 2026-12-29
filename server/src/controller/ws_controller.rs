use crate::config::error::AppError;
use crate::config::state::{
    AppState, ClientState, IpRequestCountMap, OfflineMessage, RoomEntry, RoomMap, RoomState,
};
use crate::util;
use crate::util::ip::get_ip_group;
use axum::body::Body;
use axum::extract::ws::{Message, WebSocket};
use axum::extract::{ConnectInfo, Query, State, WebSocketUpgrade};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::Response;
use futures_util::stream::StreamExt;
use futures_util::SinkExt;
use localsend::webrtc::signaling::{
    ChannelMessageKind, ClientInfo, ClientInfoWithoutId, WsClientIceCandidateMessage,
    WsClientMessage, WsClientRelayTextMessage, WsClientSdpMessage, WsServerIceCandidateMessage,
    WsServerMessage, WsServerRelayTextMessage, WsServerSdpMessage,
};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use tokio::sync::{mpsc, Mutex};
use uuid::Uuid;

/// Clients send a ping after 120 seconds without outgoing messages.
/// A client that stays silent for longer is considered dead and disconnected.
const IDLE_TIMEOUT: Duration = Duration::from_secs(300);

/// Buffer for messages to a single peer.
/// Messages to a peer with a full buffer are dropped instead of blocking the sender.
const PEER_CHANNEL_CAPACITY: usize = 128;

/// Maximum allowed length for the base64 nonce field on relayed text messages.
const MAX_NONCE_BYTES: usize = 128;

#[derive(Deserialize)]
pub struct WsQuery {
    /// `PeerRegisterDto` encoded as base64.
    pub d: String,

    /// Optional channel ID (`[A-Za-z0-9_-]{1,64}`). When omitted, falls back
    /// to legacy IP-grouped discovery room.
    #[serde(default)]
    pub c: Option<String>,

    /// Optional derived channel authentication token (`ChannelKeys::auth_token`).
    #[serde(default)]
    pub a: Option<String>,

    /// Optional server-level access token for self-hosted deployments.
    #[serde(default)]
    pub k: Option<String>,
}

fn validate_channel_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn hash_auth_token(token: &str) -> [u8; 32] {
    let digest = Sha256::digest(token.as_bytes());
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

fn auth_hashes_eq(a: &Option<[u8; 32]>, b: &Option<[u8; 32]>) -> bool {
    match (a, b) {
        (Some(x), Some(y)) => x.ct_eq(y).into(),
        (None, None) => true,
        _ => false,
    }
}

fn extract_bearer_token(headers: &HeaderMap) -> Option<&str> {
    let raw = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let (scheme, token) = raw.split_once(' ')?;
    if scheme.eq_ignore_ascii_case("bearer") && !token.trim().is_empty() {
        Some(token.trim())
    } else {
        None
    }
}

fn extract_header_value<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers
        .get(name)?
        .to_str()
        .ok()
        .map(str::trim)
        .filter(|s| !s.is_empty())
}

fn token_matches(expected: &str, provided: &str) -> bool {
    expected.as_bytes().ct_eq(provided.as_bytes()).into()
}

fn is_signed_owner_request(state: &AppState, headers: &HeaderMap, path_with_query: &str) -> bool {
    let Some(cp) = state.control_plane() else { return false };
    let Some(device_id) = headers.get("x-rmsend-device").and_then(|v| v.to_str().ok()).map(str::trim) else {
        return false;
    };
    let Some(device) = cp.find_device(device_id) else { return false };
    if device.status != "active" || device.role != "owner" {
        return false;
    }
    crate::control::auth::verify_headers_for_device(&device.public_key, &axum::http::Method::GET, path_with_query, b"", headers)
}

pub async fn ws_handler(
    State(state): State<AppState>,
    ws: WebSocketUpgrade,
    Query(payload): Query<WsQuery>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    req_uri: axum::http::Uri,
) -> Result<Response<Body>, AppError> {
    let path_with_query = req_uri.path().to_string();
    // Owner devices authenticated via X-Rmsend-* headers may connect without a
    // shared SERVER_ACCESS_TOKEN (channel password check below still applies).
    let is_owner_signed = is_signed_owner_request(&state, &headers, &path_with_query);



    if let Some(expected_token) = state.config.server_access_token.as_deref() {
        let provided = payload
            .k
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| extract_bearer_token(&headers));
        let authorized = provided
            .map(|token| {
                if token_matches(expected_token, token) {
                    return true;
                }
                if let Some(ch) = payload.c.as_deref().map(str::trim).filter(|c| validate_channel_id(c)) {
                    if localsend::crypto::channel::verify_channel_ticket(expected_token, ch, token) {
                        return true;
                    }
                    if let Some(cp) = state.control_plane() {
                        if cp.is_valid_guest_ticket(ch, token) {
                            return true;
                        }
                    }
                }
                false
            })
            .unwrap_or(false)
            || is_owner_signed;
        if !authorized {
            return Err(AppError::status(
                StatusCode::FORBIDDEN,
                Some("Invalid server access token".to_string()),
            ));
        }
    }

    // A device presenting X-Rmsend-* headers must be a valid active owner with a valid signature;
    // revoked devices are rejected outright so revoked owners cannot join rooms anonymously.
    if headers.contains_key("x-rmsend-device") {
        if let Some(cp) = state.control_plane() {
            if let Some(device_id) = headers.get("x-rmsend-device").and_then(|v| v.to_str().ok()).map(str::trim) {
                if let Some(dev) = cp.find_device(device_id) {
                    if dev.status == "revoked" {
                        return Err(AppError::status(StatusCode::FORBIDDEN, Some("Device revoked".to_string())));
                    }
                }
            }
            if !is_owner_signed {
                return Err(AppError::status(StatusCode::UNAUTHORIZED, Some("Invalid device signature".to_string())));
            }
        }
    }

    let peer_info = {
        let base64_decoded: Vec<u8> = util::base64::decode(&payload.d)
            .map_err(|_| AppError::status(StatusCode::BAD_REQUEST, None))?;

        let base64_decoded: String = String::from_utf8(base64_decoded)
            .map_err(|_| AppError::status(StatusCode::BAD_REQUEST, None))?;

        let register_dto = serde_json::from_str::<ClientInfoWithoutId>(&base64_decoded)
            .map_err(|_| AppError::status(StatusCode::BAD_REQUEST, None))?;

        ClientInfo::from(register_dto, Uuid::new_v4())
    };

    // The forwarded address is only believed when a trusted proxy sent it.
    let ip = state.trusted_proxies.client_ip(addr.ip(), &headers);
    let ip_group = get_ip_group(ip);

    let (room_key, is_channel, auth_hash) = match payload.c.as_deref().map(str::trim) {
        Some(raw_c) if !raw_c.is_empty() => {
            if !validate_channel_id(raw_c) {
                return Err(AppError::status(
                    StatusCode::BAD_REQUEST,
                    Some("Invalid channel ID".to_string()),
                ));
            }

            let auth_hash = payload
                .a
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| extract_header_value(&headers, "x-channel-auth"))
                .map(hash_auth_token);

            if state.config.require_channel_password && auth_hash.is_none() {
                return Err(AppError::status(
                    StatusCode::UNAUTHORIZED,
                    Some("Channel password required".to_string()),
                ));
            }

            let room_key = format!("ch:{raw_c}");
            let now = Instant::now();

            // Registry-backed channels enforce the authoritative server password hash.
            if let Some(cp) = state.control_plane() {
                match cp.channel_auth_lookup(raw_c) {
                    crate::control::store::ChannelAuthLookup::Deleted => {
                        return Err(AppError::status(
                            StatusCode::UNAUTHORIZED,
                            Some("Channel deleted or unavailable".to_string()),
                        ));
                    }
                    crate::control::store::ChannelAuthLookup::Active { auth_hash: expected_hash, .. } => {
                        if auth_hash.as_ref().map(|h| h.as_slice()) != Some(&expected_hash[..]) {
                            // Allow a short grace period? Requirement: old password new connections rejected.
                            return Err(AppError::status(
                                StatusCode::UNAUTHORIZED,
                                Some("Invalid channel password".to_string()),
                            ));
                        }
                        if let Some(entry) = state.rooms.read().await.get(&room_key).cloned() {
                            entry.lock().await.auth_hash = Some(expected_hash);
                        }
                    }
                    crate::control::store::ChannelAuthLookup::NotFound => {}
                }
            }
            {
                let (existing_entry, room_count) = {
                    let rooms = state.rooms.read().await;
                    (rooms.get(&room_key).cloned(), rooms.len())
                };
                if let Some(entry) = existing_entry {
                    let room = entry.lock().await;
                    if !room.is_expired(state.config.channel_idle_ttl, now) {
                        if !auth_hashes_eq(&room.auth_hash, &auth_hash) {
                            return Err(AppError::status(
                                StatusCode::UNAUTHORIZED,
                                Some("Invalid channel password".to_string()),
                            ));
                        }
                        if room.peers.len() >= state.config.max_peers_per_channel {
                            return Err(AppError::status(
                                StatusCode::TOO_MANY_REQUESTS,
                                Some("Channel peer limit reached".to_string()),
                            ));
                        }
                    }
                } else if room_count >= state.config.max_channels {
                    return Err(AppError::status(
                        StatusCode::SERVICE_UNAVAILABLE,
                        Some("Server channel limit reached".to_string()),
                    ));
                }
            }

            (room_key, true, auth_hash)
        }
        Some(_) => {
            return Err(AppError::status(
                StatusCode::BAD_REQUEST,
                Some("Invalid channel ID".to_string()),
            ));
        }
        None => (format!("ip:{ip_group}"), false, None),
    };

    Ok(ws.on_upgrade(move |socket| {
        handle_socket(
            state,
            socket,
            room_key,
            is_channel,
            ip_group,
            auth_hash,
            peer_info,
        )
    }))
}

enum JoinReject {
    Unauthorized,
    LimitReached(&'static str),
}

/// The websocket context (one per connected device) is handled here.
async fn handle_socket(
    state: AppState,
    socket: WebSocket,
    room_key: String,
    is_channel: bool,
    ip_group: String,
    auth_hash: Option<[u8; 32]>,
    peer: ClientInfo,
) {
    let peer_id = peer.id;
    let peer_token = peer.token.clone();
    let (tx, mut rx) = mpsc::channel(PEER_CHANNEL_CAPACITY);

    let mut peers_tx: Vec<mpsc::Sender<WsServerMessage>> = Vec::new();
    let mut peers: Vec<ClientInfo> = Vec::new();
    let mut offline_replay: Vec<WsServerRelayTextMessage> = Vec::new();
    let mut reject: Option<JoinReject> = None;

    if protect_ddos_request_count(
        &state.request_count_map,
        &ip_group,
        state.config.max_requests_per_ip_per_hour,
    )
    .await
    .is_err()
    {
        reject = Some(JoinReject::LimitReached("Limit reached"));
    }

    if reject.is_none() {
        let now = Instant::now();
        let max_peers = if is_channel {
            state.config.max_peers_per_channel
        } else {
            state.config.max_connections_per_ip
        };

        // Hold the outer read lock across insert so cleanup_expired_rooms cannot remove the entry mid-join.
        let maybe_existing = {
            let rooms = state.rooms.read().await;
            if let Some(entry) = rooms.get(&room_key).cloned() {
                Some((rooms, entry))
            } else {
                None
            }
        };

        let room_entry: Option<RoomEntry> = match maybe_existing {
            Some((_read_guard, entry)) => {
                let mut room = entry.lock().await;
                if is_channel && room.is_expired(state.config.channel_idle_ttl, now) {
                    *room = RoomState::new(auth_hash, now);
                }

                if is_channel && !auth_hashes_eq(&room.auth_hash, &auth_hash) {
                    reject = Some(JoinReject::Unauthorized);
                } else if room.peers.len() >= max_peers {
                    reject = Some(JoinReject::LimitReached("Limit reached"));
                } else {
                    room.last_active = now;
                    peers_tx = room.peers.values().map(|p| p.tx.clone()).collect();
                    peers = room
                        .peers
                        .iter()
                        .map(|(k, v)| ClientInfo::from(v.client.clone(), *k))
                        .collect();

                    room.peers.insert(
                        peer_id,
                        ClientState {
                            client: ClientInfoWithoutId::from(peer.clone()),
                            tx: tx.clone(),
                        },
                    );

                    // Replay queued offline messages destined for this peer token.
                    room.purge_expired_offline(now);
                    let mut retained = Vec::with_capacity(room.offline_queue.len());
                    while let Some(mut entry) = room.offline_queue.pop_front() {
                        let is_self = entry.sender_token == peer_token;
                        let already_delivered = entry.delivered_tokens.contains(&peer_token);
                        let target_matches = entry
                            .target_token
                            .as_deref()
                            .map(|t| t == peer_token)
                            .unwrap_or(true);

                        if !is_self && !already_delivered && target_matches {
                            offline_replay.push(entry.message.clone());
                            entry.delivered_tokens.insert(peer_token.clone());
                            if entry.target_token.is_some() {
                                continue;
                            }
                        }
                        retained.push(entry);
                    }
                    room.offline_queue.extend(retained);
                }
                Some(entry.clone())
            }
            None => {
                let mut rooms = state.rooms.write().await;
                let entry = match rooms.get(&room_key) {
                    Some(existing) => Some(existing.clone()),
                    None => {
                        if is_channel && rooms.len() >= state.config.max_channels {
                            reject = Some(JoinReject::LimitReached("Channel limit reached"));
                            None
                        } else {
                            let created = Arc::new(Mutex::new(RoomState::new(auth_hash, now)));
                            rooms.insert(room_key.clone(), created.clone());
                            Some(created)
                        }
                    }
                };
                if let Some(ref entry) = entry {
                    let mut room = entry.lock().await;
                    if is_channel && room.is_expired(state.config.channel_idle_ttl, now) {
                        *room = RoomState::new(auth_hash, now);
                    }

                    if is_channel && !auth_hashes_eq(&room.auth_hash, &auth_hash) {
                        reject = Some(JoinReject::Unauthorized);
                    } else if room.peers.len() >= max_peers {
                        reject = Some(JoinReject::LimitReached("Limit reached"));
                    } else {
                        room.last_active = now;
                        peers_tx = room.peers.values().map(|p| p.tx.clone()).collect();
                        peers = room
                            .peers
                            .iter()
                            .map(|(k, v)| ClientInfo::from(v.client.clone(), *k))
                            .collect();

                        room.peers.insert(
                            peer_id,
                            ClientState {
                                client: ClientInfoWithoutId::from(peer.clone()),
                                tx: tx.clone(),
                            },
                        );

                        room.purge_expired_offline(now);
                        let mut retained = Vec::with_capacity(room.offline_queue.len());
                        while let Some(mut msg_entry) = room.offline_queue.pop_front() {
                            let is_self = msg_entry.sender_token == peer_token;
                            let already_delivered = msg_entry.delivered_tokens.contains(&peer_token);
                            let target_matches = msg_entry
                                .target_token
                                .as_deref()
                                .map(|t| t == peer_token)
                                .unwrap_or(true);

                            if !is_self && !already_delivered && target_matches {
                                offline_replay.push(msg_entry.message.clone());
                                msg_entry.delivered_tokens.insert(peer_token.clone());
                                if msg_entry.target_token.is_some() {
                                    continue;
                                }
                            }
                            retained.push(msg_entry);
                        }
                        room.offline_queue.extend(retained);
                    }
                }
                drop(rooms);
                entry
            }
        };

        if reject.is_none() && room_entry.is_some() {
            let active_rooms = state.rooms.read().await.len();
            tracing::info!(
                "Connect: {room_key} / {peer_id} (rooms: {active_rooms}, peers in room: {}, replayed: {})",
                peers.len() + 1,
                offline_replay.len()
            );
        }
    }

    if let Some(reason) = reject {
        let (mut sender, _) = socket.split();
        match reason {
            JoinReject::Unauthorized => {
                let msg = serde_json::to_string(&WsServerMessage::Error {
                    code: StatusCode::UNAUTHORIZED.as_u16(),
                })
                .unwrap();
                let _ = sender.send(Message::Text(msg.into())).await;
            }
            JoinReject::LimitReached(text) => {
                let _ = sender.send(Message::Text(text.into())).await;
            }
        }
        let _ = sender.close().await;
        return;
    }

    for peer_tx in peers_tx {
        let _ = peer_tx.try_send(WsServerMessage::Join { peer: peer.clone() });
    }

    let hello_msg = WsServerMessage::Hello {
        client: peer.clone(),
        peers,
    };

    let (mut sender, mut receiver) = socket.split();

    // Send Hello and queued offline messages directly in send_task before draining rx
    // so large offline queues (>= PEER_CHANNEL_CAPACITY) can never deadlock.
    let mut send_task = tokio::spawn(async move {
        let serialized = serde_json::to_string(&hello_msg).unwrap();
        if sender.send(Message::Text(serialized.into())).await.is_err() {
            return;
        }
        for replayed in offline_replay {
            let serialized = serde_json::to_string(&WsServerMessage::RelayText(replayed)).unwrap();
            if sender.send(Message::Text(serialized.into())).await.is_err() {
                return;
            }
        }
        while let Some(msg) = rx.recv().await {
            let serialized = serde_json::to_string(&msg).unwrap();
            drop(msg);

            if sender.send(Message::Text(serialized.into())).await.is_err() {
                break;
            }
        }
    });

    let rooms_clone = state.rooms.clone();
    let message_count_map = state.message_count_map.clone();
    let config = state.config.clone();
    let room_key_clone = room_key.clone();
    let ip_group_clone = ip_group.clone();
    let peer_clone = peer.clone();
    let mut recv_task = tokio::spawn(async move {
        while let Ok(Some(Ok(msg))) = tokio::time::timeout(IDLE_TIMEOUT, receiver.next()).await {
            if let Message::Text(text) = msg {
                if let Ok(msg) = serde_json::from_str::<WsClientMessage>(&text) {
                    if protect_ddos_request_count(
                        &message_count_map,
                        &ip_group_clone,
                        config.max_messages_per_ip_per_hour,
                    )
                    .await
                    .is_err()
                    {
                        let _ = tx
                            .send(WsServerMessage::Error {
                                code: StatusCode::TOO_MANY_REQUESTS.as_u16(),
                            })
                            .await;
                        return;
                    }

                    match msg {
                        WsClientMessage::Update { info } => {
                            send_update_to_other_peers_with_lock(
                                &rooms_clone,
                                &room_key_clone,
                                peer_id,
                                info,
                            )
                            .await
                        }
                        WsClientMessage::Offer(sdp) => {
                            send_to_peer_with_lock(
                                &rooms_clone,
                                &room_key_clone,
                                peer_clone.clone(),
                                WsClientSdpMessageWrapper::Offer(sdp),
                            )
                            .await
                        }
                        WsClientMessage::Answer(sdp) => {
                            send_to_peer_with_lock(
                                &rooms_clone,
                                &room_key_clone,
                                peer_clone.clone(),
                                WsClientSdpMessageWrapper::Answer(sdp),
                            )
                            .await
                        }
                        WsClientMessage::Candidate(cand) => {
                            if cand.candidate.len() > 2048 || cand.session_id.len() > 128 {
                                continue;
                            }
                            send_candidate_to_peer_with_lock(
                                &rooms_clone,
                                &room_key_clone,
                                peer_id,
                                cand,
                            )
                            .await
                        }
                        WsClientMessage::RelayText(relay) => {
                            if relay.payload.len() > config.max_text_payload_bytes
                                || relay.nonce.len() > MAX_NONCE_BYTES
                            {
                                let _ = tx
                                    .try_send(WsServerMessage::Error {
                                        code: StatusCode::PAYLOAD_TOO_LARGE.as_u16(),
                                    });
                                continue;
                            }

                            handle_relay_text_with_lock(
                                &rooms_clone,
                                &room_key_clone,
                                peer_clone.clone(),
                                relay,
                                config.max_offline_messages_per_channel,
                                config.offline_message_ttl,
                            )
                            .await;
                        }
                    }
                }
            }
        }
    });

    // If any one of the tasks exit, abort the other.
    tokio::select! {
        rv_a = &mut send_task => {
            match rv_a {
                Ok(_) => (),
                Err(e) => tracing::warn!("Error sending messages {e:?}")
            }
            recv_task.abort();
        },
        rv_b = &mut recv_task => {
            match rv_b {
                Ok(_) => (),
                Err(e) => tracing::warn!("Error receiving messages {e:?}")
            }
            send_task.abort();
        }
    }

    let mut remaining_tx: Vec<mpsc::Sender<WsServerMessage>> = Vec::new();

    {
        let now = Instant::now();
        let entry = state.rooms.read().await.get(&room_key).cloned();
        let mut should_remove: Option<RoomEntry> = None;
        let final_active_peers = match entry {
            Some(entry) => {
                let mut room = entry.lock().await;
                room.peers.remove(&peer_id);
                room.last_active = now;
                if room.peers.is_empty() {
                    if !is_channel && room.offline_queue.is_empty() {
                        should_remove = Some(entry.clone());
                    }
                    0
                } else {
                    remaining_tx = room.peers.values().map(|p| p.tx.clone()).collect();
                    room.peers.len()
                }
            }
            None => 0,
        };

        if let Some(target_entry) = should_remove {
            let mut rooms = state.rooms.write().await;
            if let Some(current) = rooms.get(&room_key) {
                if Arc::ptr_eq(current, &target_entry) {
                    let room = current.lock().await;
                    if room.peers.is_empty() && room.offline_queue.is_empty() {
                        drop(room);
                        rooms.remove(&room_key);
                    }
                }
            }
        }

        tracing::info!("Disconnect: {room_key} / {peer_id} (peers left: {final_active_peers})");
    }

    for tx in remaining_tx {
        let _ = tx.try_send(WsServerMessage::Left { peer_id });
    }
}

async fn send_update_to_other_peers_with_lock(
    rooms: &RoomMap,
    room_key: &str,
    peer_id: Uuid,
    info: ClientInfoWithoutId,
) {
    let mut peers_tx: Vec<mpsc::Sender<WsServerMessage>> = Vec::new();
    let response_info = ClientInfo::from(info.clone(), peer_id);
    if let Some(entry) = rooms.read().await.get(room_key).cloned() {
        let mut room = entry.lock().await;
        room.last_active = Instant::now();
        if let Some(peer_state) = room.peers.get_mut(&peer_id) {
            peer_state.client = info;

            peers_tx = room
                .peers
                .iter()
                .filter(|(k, _)| *k != &peer_id)
                .map(|(_, v)| v.tx.clone())
                .collect();
        }
    }

    for peer_tx in peers_tx {
        let _ = peer_tx.try_send(WsServerMessage::Update {
            peer: response_info.clone(),
        });
    }
}

enum WsClientSdpMessageWrapper {
    Offer(WsClientSdpMessage),
    Answer(WsClientSdpMessage),
}

async fn send_to_peer_with_lock(
    rooms: &RoomMap,
    room_key: &str,
    origin_peer: ClientInfo,
    message: WsClientSdpMessageWrapper,
) {
    let target = match &message {
        WsClientSdpMessageWrapper::Offer(inner) => inner.target,
        WsClientSdpMessageWrapper::Answer(inner) => inner.target,
    };

    let mut target_peer_tx: Option<mpsc::Sender<WsServerMessage>> = None;
    if let Some(entry) = rooms.read().await.get(room_key).cloned() {
        let mut room = entry.lock().await;
        room.last_active = Instant::now();
        if let Some(peer_state) = room.peers.get(&target) {
            target_peer_tx = Some(peer_state.tx.clone());
        }
    }

    if let Some(tx) = target_peer_tx {
        let server_message = match message {
            WsClientSdpMessageWrapper::Offer(inner) => WsServerMessage::Offer(WsServerSdpMessage {
                peer: origin_peer,
                session_id: inner.session_id,
                sdp: inner.sdp,
            }),
            WsClientSdpMessageWrapper::Answer(inner) => {
                WsServerMessage::Answer(WsServerSdpMessage {
                    peer: origin_peer,
                    session_id: inner.session_id,
                    sdp: inner.sdp,
                })
            }
        };

        let _ = tx.try_send(server_message);
    }
}

async fn send_candidate_to_peer_with_lock(
    rooms: &RoomMap,
    room_key: &str,
    origin_peer_id: Uuid,
    cand: WsClientIceCandidateMessage,
) {
    let mut target_peer_tx: Option<mpsc::Sender<WsServerMessage>> = None;
    if let Some(entry) = rooms.read().await.get(room_key).cloned() {
        let mut room = entry.lock().await;
        room.last_active = Instant::now();
        if let Some(peer_state) = room.peers.get(&cand.target) {
            target_peer_tx = Some(peer_state.tx.clone());
        }
    }

    if let Some(tx) = target_peer_tx {
        let _ = tx.try_send(WsServerMessage::Candidate(WsServerIceCandidateMessage {
            peer_id: origin_peer_id,
            session_id: cand.session_id,
            candidate: cand.candidate,
            sdp_mid: cand.sdp_mid,
            sdp_mline_index: cand.sdp_mline_index,
        }));
    }
}

async fn handle_relay_text_with_lock(
    rooms: &RoomMap,
    room_key: &str,
    origin_peer: ClientInfo,
    relay: WsClientRelayTextMessage,
    max_offline_messages: usize,
    offline_ttl: Duration,
) {
    let live_message = WsServerRelayTextMessage {
        message_id: relay.message_id,
        sender: origin_peer.clone(),
        kind: relay.kind,
        encrypted: relay.encrypted,
        nonce: relay.nonce,
        payload: relay.payload,
        created_at: relay.created_at,
        offline: false,
    };

    let mut recipients: Vec<mpsc::Sender<WsServerMessage>> = Vec::new();
    if let Some(entry) = rooms.read().await.get(room_key).cloned() {
        let now = Instant::now();
        let mut room = entry.lock().await;
        room.last_active = now;
        room.purge_expired_offline(now);

        let mut delivered_tokens = HashSet::new();
        delivered_tokens.insert(origin_peer.token.clone());

        match relay.target {
            Some(target_uuid) => {
                if let Some(target_state) = room.peers.get(&target_uuid) {
                    recipients.push(target_state.tx.clone());
                    delivered_tokens.insert(target_state.client.token.clone());
                } else if relay.store_offline
                    && relay.kind != ChannelMessageKind::FileFallback
                    && max_offline_messages > 0
                {
                    if let Some(target_token) = relay.target_token {
                        enqueue_offline_message(
                            &mut room,
                            live_message.clone(),
                            Some(target_token),
                            origin_peer.token,
                            delivered_tokens,
                            max_offline_messages,
                            now + offline_ttl,
                        );
                    }
                }
            }
            None => {
                for (id, peer_state) in &room.peers {
                    if *id != origin_peer.id {
                        recipients.push(peer_state.tx.clone());
                        delivered_tokens.insert(peer_state.client.token.clone());
                    }
                }

                if relay.store_offline
                    && relay.kind != ChannelMessageKind::FileFallback
                    && max_offline_messages > 0
                {
                    enqueue_offline_message(
                        &mut room,
                        live_message.clone(),
                        None,
                        origin_peer.token,
                        delivered_tokens,
                        max_offline_messages,
                        now + offline_ttl,
                    );
                }
            }
        }
    }

    let wire_msg = WsServerMessage::RelayText(live_message);
    for peer_tx in recipients {
        let _ = peer_tx.try_send(wire_msg.clone());
    }
}

fn enqueue_offline_message(
    room: &mut RoomState,
    mut message: WsServerRelayTextMessage,
    target_token: Option<String>,
    sender_token: String,
    delivered_tokens: HashSet<String>,
    max_offline_messages: usize,
    expires_at: Instant,
) {
    if room
        .offline_queue
        .iter()
        .any(|existing| existing.message.message_id == message.message_id)
    {
        return;
    }

    while room.offline_queue.len() >= max_offline_messages {
        room.offline_queue.pop_front();
    }

    message.offline = true;
    room.offline_queue.push_back(OfflineMessage {
        message,
        target_token,
        sender_token,
        delivered_tokens,
        expires_at,
    });
}

async fn protect_ddos_request_count(
    request_count_map: &IpRequestCountMap,
    ip_group: &str,
    max_requests: u32,
) -> Result<(), AppError> {
    let mut request_count_map = request_count_map.lock().await;
    let count = request_count_map.entry(ip_group.to_string()).or_insert(0);
    if *count >= max_requests {
        return Err(AppError::status(StatusCode::TOO_MANY_REQUESTS, None));
    }
    *count += 1;
    Ok(())
}
