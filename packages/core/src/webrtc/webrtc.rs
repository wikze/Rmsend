use crate::crypto;
use crate::crypto::token::{SigningTokenKey, VerifyingTokenKey};
use crate::model::transfer::FileDto;
use crate::util::base64;
use crate::webrtc::signaling::{
    ManagedSignalingConnection, WsClientIceCandidateMessage, WsServerIceCandidateMessage,
    WsServerSdpMessage,
};
use anyhow::Result;
use bytes::{Bytes, BytesMut};
use flate2::read::ZlibDecoder;
use flate2::write::ZlibEncoder;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::io::{Read, Write};
use std::net::IpAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, Notify};
use uuid::Uuid;
use webrtc::api::setting_engine::SettingEngine;
use webrtc::api::APIBuilder;
use webrtc::data_channel::data_channel_init::RTCDataChannelInit;
use webrtc::data_channel::data_channel_message::DataChannelMessage;
use webrtc::data_channel::RTCDataChannel;
use webrtc::ice_transport::ice_candidate::{RTCIceCandidate, RTCIceCandidateInit};
use webrtc::ice_transport::ice_candidate_type::RTCIceCandidateType;
use webrtc::ice_transport::ice_connection_state::RTCIceConnectionState;
use webrtc::ice_transport::ice_server::RTCIceServer;
use webrtc::peer_connection::configuration::RTCConfiguration;
use webrtc::peer_connection::peer_connection_state::RTCPeerConnectionState;
use webrtc::peer_connection::sdp::session_description::RTCSessionDescription;
use webrtc::peer_connection::RTCPeerConnection;

/// Nonce message exchanged by both peers
/// starting with the sending peer.
#[derive(Debug, Deserialize, Serialize)]
struct RTCNonceMessage {
    /// Nonce to be used to hash in combination with the public key.
    /// Encoded in base64 (url-safe without padding).
    nonce: String,
}

/// Sending peer sends the token.
#[derive(Debug, Deserialize, Serialize)]
struct RTCTokenRequest {
    /// Token using the received nonce and the public key.
    /// HASH_METHOD.HASH.SIGN_METHOD.SIGN
    token: String,
}

/// Receiving peer sends the token as well but
/// also the status for the next step.
/// After this step, the sending peer may close the connection due to `InvalidSignature`.
#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "SCREAMING_SNAKE_CASE")]
enum RTCTokenResponse {
    Ok { token: String },
    PinRequired { token: String },
    InvalidSignature,
}

/// This struct is used by both sender and receiver.
/// (1) The sender tries to resolve PIN first, waiting for `RTCPinReceivingResponse`.
/// (2) The receiver tries to resolve PIN, waiting for `RTCPinSendingResponse`.
///
/// This step may be skipped by the sending peer if `RTCInitResponse` is `Ok`.
/// In this case, the sending peer sends the `RTCPinSendingResponse` right away.
#[derive(Debug, Deserialize, Serialize)]
struct RTCPinMessage {
    pin: String,
}

/// Response to the PIN message by the receiving peer.
#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "SCREAMING_SNAKE_CASE")]
enum RTCPinReceivingResponse {
    Ok,
    PinRequired,
    TooManyAttempts,
}

/// Response to the PIN message by the sending peer.
#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "SCREAMING_SNAKE_CASE")]
enum RTCPinSendingResponse {
    Ok { files: Vec<FileDto> },
    PinRequired,
    TooManyAttempts,
}

/// Sent by receiving peer after receiving `RTCPinSendingResponse::Ok`.
#[derive(Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "SCREAMING_SNAKE_CASE")]
enum RTCFileListResponse {
    Ok {
        files: HashMap<String, String>,
    },
    Pair {
        #[serde(rename = "publicKey")]
        public_key: String,
    },
    Declined,
    InvalidSignature,
}

/// Pair response by the sending peer.
#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "status", rename_all = "SCREAMING_SNAKE_CASE")]
enum RTCPairResponse {
    Ok {
        #[serde(rename = "publicKey")]
        public_key: String,
    },
    PairDeclined,
    InvalidSignature,
}

#[derive(Debug)]
pub struct RTCFile {
    pub file_id: String,
    pub binary_rx: mpsc::Receiver<Bytes>,
}

#[derive(Debug)]
struct RTCFileState {
    file_id: String,
    size: u64,
    received: u64,
    binary_tx: mpsc::Sender<Bytes>,
}

#[derive(Debug, Deserialize, Serialize)]
struct RTCSendFileHeaderRequest {
    pub id: String,
    pub token: String,
}

#[derive(Debug, Deserialize, Serialize)]
pub struct RTCSendFileResponse {
    pub id: String,
    pub success: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Eq, PartialEq)]
pub enum RTCStatus {
    /// Received remote SDP offer/answer. Ready to start P2P connection.
    SdpExchanged,

    /// Opened data channel. Ready to further communication.
    Connected,

    /// PIN is required to proceed.
    PinRequired,

    /// Too many attempts. Connection is closed.
    TooManyAttempts,

    /// Declined by the receiving peer.
    Declined,

    /// Files are being sent.
    Sending,

    /// Data channel closed. Connection is closed.
    Finished,

    /// Error occurred. Connection is closed.
    Error(String),
}

#[derive(Debug, Eq, PartialEq)]
pub struct RTCFileError {
    pub file_id: String,
    pub error: String,
}

#[derive(Debug, Eq, PartialEq)]
pub struct PinConfig {
    pub pin: String,
    pub max_tries: u8,
}

const CHANNEL_LABEL: &str = "data";
const SDP_ANSWER_TIMEOUT: Duration = Duration::from_secs(20);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const INITIAL_GATHER_TIMEOUT: Duration = Duration::from_millis(350);
const INITIAL_GATHER_GRACE: Duration = Duration::from_millis(60);
const DC_BUFFERED_LOW_THRESHOLD: usize = 512 * 1024;
const DC_BUFFERED_HIGH_WATER: usize = 2 * 1024 * 1024;

async fn detect_connection_route(peer_connection: &RTCPeerConnection) -> Option<String> {
    let pair = peer_connection
        .sctp()
        .transport()
        .ice_transport()
        .get_selected_candidate_pair()
        .await?;
    let text = pair.to_string();
    let is_relay = text.contains(" relay ");
    Some(if is_relay {
        "TURN 中继".to_string()
    } else {
        "P2P 直连".to_string()
    })
}

async fn wait_for_dc_send_window(data_channel: &Arc<RTCDataChannel>, low_notify: &Notify) {
    while data_channel.buffered_amount().await >= DC_BUFFERED_HIGH_WATER {
        let notified = low_notify.notified();
        tokio::pin!(notified);
        if data_channel.buffered_amount().await < DC_BUFFERED_HIGH_WATER {
            break;
        }
        let _ = tokio::time::timeout(Duration::from_millis(25), notified).await;
    }
}

fn is_usable_ice_ip(ip: IpAddr) -> bool {
    if ip.is_unspecified() || ip.is_multicast() || ip.is_loopback() {
        return false;
    }
    match ip {
        IpAddr::V4(v4) => {
            if v4.is_link_local() || v4.is_broadcast() {
                return false;
            }
            let octets = v4.octets();
            // Reject RFC 2544 benchmark range (198.18.0.0/15), commonly used as Fake-IP by Clash/Mihomo TUN.
            if octets[0] == 198 && (octets[1] == 18 || octets[1] == 19) {
                return false;
            }
            true
        }
        IpAddr::V6(v6) => {
            // Reject IPv6 link-local (fe80::/10); keep global unicast (2000::/3) for direct cross-ISP P2P.
            (v6.segments()[0] & 0xffc0) != 0xfe80
        }
    }
}

fn has_turn_server(ice_servers: &[IceServerConfig]) -> bool {
    ice_servers.iter().any(|cfg| {
        cfg.urls.iter().any(|url| {
            let lower = url.trim().to_ascii_lowercase();
            lower.starts_with("turn:") || lower.starts_with("turns:")
        })
    })
}

struct IceGatherTracker {
    has_srflx: AtomicBool,
    has_relay: AtomicBool,
    notify: Notify,
}

impl IceGatherTracker {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            has_srflx: AtomicBool::new(false),
            has_relay: AtomicBool::new(false),
            notify: Notify::new(),
        })
    }

    fn record(&self, typ: RTCIceCandidateType) {
        match typ {
            RTCIceCandidateType::Srflx => {
                self.has_srflx.store(true, Ordering::SeqCst);
                self.notify.notify_waiters();
            }
            RTCIceCandidateType::Relay => {
                self.has_relay.store(true, Ordering::SeqCst);
                self.notify.notify_waiters();
            }
            _ => {}
        }
    }

    fn is_ready(&self, has_turn: bool) -> bool {
        if has_turn {
            self.has_srflx.load(Ordering::SeqCst) && self.has_relay.load(Ordering::SeqCst)
        } else {
            self.has_srflx.load(Ordering::SeqCst)
        }
    }
}

fn attach_ice_candidate_tracker(
    peer_connection: &RTCPeerConnection,
) -> (
    Arc<IceGatherTracker>,
    mpsc::UnboundedReceiver<Option<RTCIceCandidateInit>>,
) {
    let tracker = IceGatherTracker::new();
    let tracker_cb = Arc::clone(&tracker);
    let (cand_tx, cand_rx) = mpsc::unbounded_channel();
    peer_connection.on_ice_candidate(Box::new(move |candidate: Option<RTCIceCandidate>| {
        if let Some(c) = candidate {
            tracker_cb.record(c.typ);
            if let Ok(init) = c.to_json() {
                let _ = cand_tx.send(Some(init));
            }
        } else {
            let _ = cand_tx.send(None);
        }
        Box::pin(async {})
    }));
    (tracker, cand_rx)
}

fn spawn_local_trickle_task(
    signaling: ManagedSignalingSender,
    session_id: String,
    target_id: Uuid,
    initial_sdp: String,
    mut local_cand_rx: mpsc::UnboundedReceiver<Option<RTCIceCandidateInit>>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(maybe_init) = local_cand_rx.recv().await {
            let Some(init) = maybe_init else {
                break;
            };
            if init.candidate.is_empty() || initial_sdp.contains(&init.candidate) {
                continue;
            }
            let _ = signaling
                .send_candidate(WsClientIceCandidateMessage {
                    session_id: session_id.clone(),
                    target: target_id,
                    candidate: init.candidate,
                    sdp_mid: init.sdp_mid,
                    sdp_mline_index: init.sdp_mline_index,
                })
                .await;
        }
    })
}

fn spawn_remote_trickle_task(
    peer_connection: Arc<RTCPeerConnection>,
    mut remote_cand_rx: mpsc::UnboundedReceiver<WsServerIceCandidateMessage>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        while let Some(cand) = remote_cand_rx.recv().await {
            if cand.candidate.is_empty() {
                continue;
            }
            let _ = peer_connection
                .add_ice_candidate(RTCIceCandidateInit {
                    candidate: cand.candidate,
                    sdp_mid: cand.sdp_mid,
                    sdp_mline_index: cand.sdp_mline_index,
                    username_fragment: None,
                })
                .await;
        }
    })
}

struct TrickleAbortGuard {
    handles: Vec<tokio::task::JoinHandle<()>>,
}

impl TrickleAbortGuard {
    fn new() -> Self {
        Self {
            handles: Vec::new(),
        }
    }

    fn push(&mut self, handle: tokio::task::JoinHandle<()>) {
        self.handles.push(handle);
    }

    fn abort_all(&mut self) {
        for handle in self.handles.drain(..) {
            handle.abort();
        }
    }
}

impl Drop for TrickleAbortGuard {
    fn drop(&mut self) {
        self.abort_all();
    }
}

#[derive(Clone)]
struct ManagedSignalingSender {
    tx: mpsc::Sender<crate::webrtc::signaling::WsClientMessage>,
}

impl ManagedSignalingSender {
    async fn send_candidate(&self, msg: WsClientIceCandidateMessage) -> Result<()> {
        self.tx
            .send(crate::webrtc::signaling::WsClientMessage::Candidate(msg))
            .await?;
        Ok(())
    }
}

async fn wait_for_ice_gathering_with_timeouts(
    gather_complete: &mut mpsc::Receiver<()>,
    tracker: &IceGatherTracker,
    has_turn: bool,
    hard_timeout: Duration,
    grace: Duration,
) {
    let deadline = tokio::time::Instant::now() + hard_timeout;

    loop {
        if tracker.is_ready(has_turn) {
            break;
        }
        let notified = tracker.notify.notified();
        tokio::pin!(notified);
        if tracker.is_ready(has_turn) {
            break;
        }
        tokio::select! {
            _ = gather_complete.recv() => return,
            _ = tokio::time::sleep_until(deadline) => return,
            _ = &mut notified => {}
        }
    }

    let grace_deadline = std::cmp::min(tokio::time::Instant::now() + grace, deadline);
    tokio::select! {
        _ = gather_complete.recv() => {}
        _ = tokio::time::sleep_until(grace_deadline) => {}
    }
}

async fn wait_for_ice_gathering(
    gather_complete: &mut mpsc::Receiver<()>,
    tracker: &IceGatherTracker,
    has_turn: bool,
) {
    wait_for_ice_gathering_with_timeouts(
        gather_complete,
        tracker,
        has_turn,
        INITIAL_GATHER_TIMEOUT,
        INITIAL_GATHER_GRACE,
    )
    .await;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PeerTerminalState {
    Failed(&'static str),
    Disconnected,
    Closed,
}

fn summarize_sdp_candidates(sdp: &str) -> (usize, usize, usize) {
    let mut host = 0usize;
    let mut srflx = 0usize;
    let mut relay = 0usize;
    for line in sdp.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with("a=candidate:") {
            continue;
        }
        if trimmed.contains(" typ host") {
            host += 1;
        } else if trimmed.contains(" typ srflx") {
            srflx += 1;
        } else if trimmed.contains(" typ relay") {
            relay += 1;
        }
    }
    (host, srflx, relay)
}

fn format_candidate_diag(local_sdp: &str, remote_sdp: &str) -> String {
    let (lh, ls, lr) = summarize_sdp_candidates(local_sdp);
    let (rh, rs, rr) = summarize_sdp_candidates(remote_sdp);
    format!("本端候选 host={lh}/srflx={ls}/relay={lr}, 对端候选 host={rh}/srflx={rs}/relay={rr}")
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct IceServerConfig {
    pub urls: Vec<String>,
    pub username: Option<String>,
    pub credential: Option<String>,
}

fn to_rtc_ice_servers(ice_servers: Vec<IceServerConfig>) -> Vec<RTCIceServer> {
    ice_servers
        .into_iter()
        .filter(|cfg| !cfg.urls.is_empty())
        .map(|cfg| RTCIceServer {
            urls: cfg.urls,
            username: cfg.username.unwrap_or_default(),
            credential: cfg.credential.unwrap_or_default(),
            ..Default::default()
        })
        .collect()
}

pub async fn send_offer(
    signaling: &ManagedSignalingConnection,
    ice_servers: Vec<IceServerConfig>,
    target_id: Uuid,
    signing_key: SigningTokenKey,
    expecting_public_key: Option<Box<dyn VerifyingTokenKey + Send>>,
    pin: Option<PinConfig>,
    files: Vec<FileDto>,
    status_tx: mpsc::Sender<RTCStatus>,
    selected_files_tx: oneshot::Sender<HashSet<String>>,
    error_tx: mpsc::Sender<RTCFileError>,
    pin_tx: mpsc::Sender<oneshot::Sender<String>>,
    pair_tx: oneshot::Sender<oneshot::Sender<bool>>,
    mut sending_rx: mpsc::Receiver<RTCFile>,
    route_slot: Option<Arc<tokio::sync::Mutex<Option<String>>>>,
) -> Result<()> {
    let has_turn = has_turn_server(&ice_servers);
    let (peer_connection, mut done_rx) = create_peer_connection(ice_servers).await?;

    let data_channel = peer_connection
        .create_data_channel(
            CHANNEL_LABEL,
            Some(RTCDataChannelInit {
                ordered: Some(true),
                max_packet_life_time: None,
                max_retransmits: None,
                protocol: None,
                negotiated: None,
            }),
        )
        .await?;

    let (connected_tx, mut connected_rx) = mpsc::channel::<()>(1);
    data_channel.on_open(Box::new(move || {
        Box::pin(async move {
            let _ = connected_tx.send(()).await;
        })
    }));

    let mut receive_rx = to_receive_stream(&data_channel, 128);
    let connected_flag = Arc::new(AtomicBool::new(false));
    let low_notify = Arc::new(Notify::new());
    data_channel
        .set_buffered_amount_low_threshold(DC_BUFFERED_LOW_THRESHOLD)
        .await;
    let low_notify_cb = Arc::clone(&low_notify);
    data_channel
        .on_buffered_amount_low(Box::new(move || {
            let low_notify_cb = Arc::clone(&low_notify_cb);
            Box::pin(async move {
                low_notify_cb.notify_waiters();
            })
        }))
        .await;

    let session_id = Uuid::new_v4().to_string();
    let remote_cand_rx = signaling.subscribe_candidates(session_id.clone()).await;
    let mut trickle_guard = TrickleAbortGuard::new();

    let (gather_tracker, local_cand_rx) = attach_ice_candidate_tracker(&peer_connection);
    let offer = match peer_connection.create_offer(None).await {
        Ok(o) => o,
        Err(e) => {
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e.into());
        }
    };
    let mut gather_complete = peer_connection.gathering_complete_promise().await;
    if let Err(e) = peer_connection.set_local_description(offer).await {
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e.into());
    }
    wait_for_ice_gathering(&mut gather_complete, &gather_tracker, has_turn).await;

    let Some(local_description) = peer_connection.local_description().await else {
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(anyhow::anyhow!("Could not generate local_description"));
    };

    let (tx_answer, rx_answer) = oneshot::channel();
    signaling
        .on_answer(session_id.clone(), |message| {
            let _ = tx_answer.send(message.sdp);
        })
        .await;

    if let Err(e) = signaling
        .send_offer(
            session_id.clone(),
            target_id,
            encode_sdp(&local_description.sdp),
        )
        .await
    {
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e);
    }

    trickle_guard.push(spawn_local_trickle_task(
        ManagedSignalingSender {
            tx: signaling.sender_clone(),
        },
        session_id.clone(),
        target_id,
        local_description.sdp.clone(),
        local_cand_rx,
    ));

    let remote_desc = match tokio::time::timeout(SDP_ANSWER_TIMEOUT, rx_answer).await {
        Ok(Ok(sdp)) => sdp,
        Ok(Err(e)) => {
            trickle_guard.abort_all();
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e.into());
        }
        Err(_) => {
            trickle_guard.abort_all();
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(anyhow::anyhow!(
                "等待对方响应连接超时（{}秒）",
                SDP_ANSWER_TIMEOUT.as_secs()
            ));
        }
    };

    if let Err(e) = status_tx.send(RTCStatus::SdpExchanged).await {
        trickle_guard.abort_all();
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e.into());
    }

    let remote_desc_sdp = match decode_sdp(&remote_desc) {
        Ok(s) => s,
        Err(e) => {
            trickle_guard.abort_all();
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e);
        }
    };
    let candidate_diag = format_candidate_diag(&local_description.sdp, &remote_desc_sdp);
    tracing::info!("WebRTC SDP exchanged ({candidate_diag})");
    let answer = match RTCSessionDescription::answer(remote_desc_sdp) {
        Ok(a) => a,
        Err(e) => {
            trickle_guard.abort_all();
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e.into());
        }
    };

    if let Err(e) = peer_connection.set_remote_description(answer).await {
        trickle_guard.abort_all();
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e.into());
    }

    trickle_guard.push(spawn_remote_trickle_task(
        Arc::clone(&peer_connection),
        remote_cand_rx,
    ));

    let mut send_task = {
        let data_channel = Arc::clone(&data_channel);
        let status_tx = status_tx.clone();
        let connected_flag = Arc::clone(&connected_flag);
        let peer_connection_for_route = Arc::clone(&peer_connection);
        let low_notify = Arc::clone(&low_notify);
        tokio::spawn(async move {
            let (nonce, remote_token, token_response) = tokio::time::timeout(
                CONNECT_TIMEOUT,
                async {
                    connected_rx
                        .recv()
                        .await
                        .ok_or_else(|| anyhow::anyhow!("Data channel not opened"))?;

                    wait_buffer_empty(&data_channel).await;

                    tracing::debug!("Data channel opened. Exchanging nonce...");

                    // Nonce exchange
                    let nonce = {
                        let mut local_nonce = crypto::nonce::generate_nonce();
                        data_channel
                            .send_text(&serde_json::to_string(&RTCNonceMessage {
                                nonce: base64::encode(&local_nonce),
                            })?)
                            .await
                            .map_err(|e| anyhow::anyhow!("Failed to send nonce: {e}"))?;

                        let mut remote_nonce = receive_nonce(&mut receive_rx).await?;

                        // Final nonce: sender_nonce || receiver_nonce
                        local_nonce.append(&mut remote_nonce);
                        local_nonce
                    };

                    tracing::debug!("Nonce exchanged. Exchanging token...");

                    // Token exchange
                    let local_token = crypto::token::generate_token_nonce(&signing_key, &nonce)
                        .map_err(|e| anyhow::anyhow!("Failed to generate token: {e}"))?;

                    data_channel
                        .send_text(&serde_json::to_string(&RTCTokenRequest {
                            token: local_token,
                        })?)
                        .await
                        .map_err(|e| anyhow::anyhow!("Failed to send token: {e}"))?;

                    let token_response: RTCTokenResponse = match receive_rx.recv().await {
                        Some(msg) => {
                            if !msg.is_string {
                                return Err(anyhow::anyhow!("Expected string message"));
                            }

                            serde_json::from_slice(&msg.data)?
                        }
                        None => {
                            return Err(anyhow::anyhow!("Failed to receive token response"));
                        }
                    };

                    let remote_token = match &token_response {
                        RTCTokenResponse::Ok { token } | RTCTokenResponse::PinRequired { token } => {
                            if let Some(expecting_public_key) = expecting_public_key {
                                if !crypto::token::verify_token_nonce(
                                    &*expecting_public_key,
                                    &token,
                                    &nonce,
                                ) {
                                    return Err(anyhow::anyhow!("Invalid token signature or nonce"));
                                }
                            }
                            token.to_owned()
                        }
                        RTCTokenResponse::InvalidSignature => {
                            return Err(anyhow::anyhow!(
                                "Invalid token signature from receiving peer"
                            ));
                        }
                    };

                    tracing::debug!("Tokens exchanged.");

                    Ok::<_, anyhow::Error>((nonce, remote_token, token_response))
                },
            )
            .await
            .map_err(|_| {
                anyhow::anyhow!(
                    "建立 P2P/中继数据通道超时（{}秒）",
                    CONNECT_TIMEOUT.as_secs()
                )
            })??;

            if let RTCTokenResponse::PinRequired { .. } = token_response {
                tracing::debug!("PIN challenge by receiver... (I need to send correct PIN)");
                handle_pin::<()>(
                    &data_channel,
                    &status_tx,
                    &pin_tx,
                    &mut receive_rx,
                    false,
                    |data| {
                        let Ok(pin_res) = serde_json::from_slice::<RTCPinReceivingResponse>(&data)
                        else {
                            return ChallengePinResult::ParseError(anyhow::anyhow!(
                                "Failed to parse pin response"
                            ));
                        };

                        match pin_res {
                            RTCPinReceivingResponse::Ok => ChallengePinResult::Ok(()),
                            RTCPinReceivingResponse::PinRequired => ChallengePinResult::PinRequired,
                            RTCPinReceivingResponse::TooManyAttempts => {
                                ChallengePinResult::TooManyAttempts
                            }
                        }
                    },
                )
                .await?;

                tracing::debug!("PIN challenge done.");
            }

            if let Some(pin) = &pin {
                tracing::debug!("PIN challenge by sender... (I need to verify the correct PIN)");
                verify_pin(
                    pin,
                    &data_channel,
                    &status_tx,
                    &mut receive_rx,
                    true,
                    |data_channel, result| {
                        let data_channel = Arc::clone(&data_channel);
                        async move {
                            send_string_in_chunks(
                                &data_channel,
                                serde_json::to_string(&match result {
                                    VerifyPinResult::PinRequired => {
                                        RTCPinSendingResponse::PinRequired
                                    }
                                    VerifyPinResult::TooManyAttempts => {
                                        RTCPinSendingResponse::TooManyAttempts
                                    }
                                })?,
                                |data_channel, chunk| async move {
                                    data_channel.send(&chunk).await?;
                                    Ok(data_channel)
                                },
                            )
                            .await?;

                            send_delimiter(&data_channel).await?;

                            Ok(())
                        }
                    },
                )
                .await?;
            }

            connected_flag.store(true, Ordering::SeqCst);
            if let Some(route) = detect_connection_route(&peer_connection_for_route).await {
                tracing::info!("WebRTC data channel connected via {route}");
                if let Some(slot) = &route_slot {
                    *slot.lock().await = Some(route);
                }
            }
            status_tx.send(RTCStatus::Connected).await?;

            {
                // send file list message
                let file_list_req = serde_json::to_string(&RTCPinSendingResponse::Ok { files })?;

                let result = send_string_in_chunks(
                    Arc::clone(&data_channel),
                    file_list_req,
                    |data_channel, chunk| async move {
                        data_channel.send(&chunk).await?;
                        Ok(data_channel)
                    },
                )
                .await;

                if let Err(e) = result {
                    let _ = status_tx.try_send(RTCStatus::Error(format!(
                        "Failed to send file list message: {e}"
                    )));
                    return Err(e.into());
                }

                if let Err(e) = send_delimiter(&data_channel).await {
                    let _ = status_tx.try_send(RTCStatus::Error(format!(
                        "Failed to send file list message: {e}"
                    )));
                    return Err(e.into());
                }
            }

            tracing::debug!("Sent file list message. Waiting for file tokens...");

            // Receive file tokens
            let file_list_res = {
                let bytes = receive_string_from_chunks(&mut receive_rx).await;
                let parsed: RTCFileListResponse = serde_json::from_slice(&*bytes).map_err(|e| {
                    anyhow::anyhow!("Failed to deserialize file list response: {e}")
                })?;
                parsed
            };

            let file_map = match file_list_res {
                RTCFileListResponse::Ok { files } => files,
                RTCFileListResponse::Pair { public_key } => {
                    tracing::debug!("Pair request received. Sending pair response...");
                    let signature_identifier =
                        crypto::token::extract_signature_identifier(&remote_token)
                            .ok_or(anyhow::anyhow!("Failed to extract signature identifier"))?;
                    let parsed_key =
                        crypto::token::parse_public_key(&public_key, signature_identifier)?;
                    if !crypto::token::verify_token_nonce(&*parsed_key, &remote_token, &nonce) {
                        wait_buffer_empty(&data_channel).await;
                        data_channel
                            .send_text(&serde_json::to_string(&RTCPairResponse::InvalidSignature)?)
                            .await?;
                        return Err(anyhow::anyhow!("Invalid token signature or nonce"));
                    }

                    let (pair_res_tx, pair_res_rx) = oneshot::channel::<bool>();
                    if pair_tx.send(pair_res_tx).is_err() {
                        return Err(anyhow::anyhow!("Failed to send pair response"));
                    }

                    let pair_user_response = pair_res_rx.await?;
                    if pair_user_response {
                        data_channel
                            .send_text(&serde_json::to_string(&RTCPairResponse::Ok { public_key })?)
                            .await?;
                    } else {
                        data_channel
                            .send_text(&serde_json::to_string(&RTCPairResponse::PairDeclined)?)
                            .await?;
                    }

                    let file_list_res = {
                        let bytes = receive_string_from_chunks(&mut receive_rx).await;
                        let parsed: RTCFileListResponse =
                            serde_json::from_slice(&*bytes).map_err(|e| {
                                anyhow::anyhow!("Failed to deserialize file list response: {e}")
                            })?;
                        parsed
                    };

                    match file_list_res {
                        RTCFileListResponse::Ok { files } => files,
                        RTCFileListResponse::Declined => {
                            tracing::debug!("Declined by the receiving peer.");
                            let _ = status_tx.send(RTCStatus::Declined).await;
                            return Ok(());
                        }
                        RTCFileListResponse::InvalidSignature => {
                            let _ = status_tx
                                .send(RTCStatus::Error(
                                    "Invalid signature (not expected)".to_owned(),
                                ))
                                .await;
                            return Err(anyhow::anyhow!("Invalid signature (not expected)"));
                        }
                        RTCFileListResponse::Pair { .. } => {
                            let _ = status_tx
                                .send(RTCStatus::Error("Unexpected pair response".to_owned()))
                                .await;
                            return Err(anyhow::anyhow!("Unexpected pair response"));
                        }
                    }
                }
                RTCFileListResponse::Declined => {
                    tracing::debug!("Declined by the receiving peer.");
                    let _ = status_tx.send(RTCStatus::Declined).await;
                    return Ok(());
                }
                RTCFileListResponse::InvalidSignature => {
                    // This is not expected because the public key is not sent yet.
                    // Likely a bug in the implementation on the receiving side.
                    let _ = status_tx
                        .send(RTCStatus::Error(
                            "Invalid signature (not expected)".to_owned(),
                        ))
                        .await;
                    return Err(anyhow::anyhow!("Invalid signature (not expected)"));
                }
            };

            // Publish selected files
            if selected_files_tx
                .send(file_map.keys().cloned().collect())
                .is_err()
            {
                let error = "Could not publish selection";
                let _ = status_tx.send(RTCStatus::Error(error.to_owned())).await;
                return Err(anyhow::anyhow!(error));
            }

            tracing::debug!("Received file tokens. Sending files...");

            while let Some(message) = sending_rx.recv().await {
                let file_token = match file_map.get(&message.file_id) {
                    Some(file_token) => file_token,
                    None => {
                        let _ = error_tx
                            .send(RTCFileError {
                                file_id: message.file_id,
                                error: "Failed to get file token".to_string(),
                            })
                            .await;

                        continue;
                    }
                };

                let header = RTCSendFileHeaderRequest {
                    id: message.file_id.clone(),
                    token: file_token.clone(),
                };

                if let Err(e) = data_channel
                    .send_text(serde_json::to_string(&header)?)
                    .await
                {
                    let _ = error_tx
                        .send(RTCFileError {
                            file_id: message.file_id,
                            error: e.to_string(),
                        })
                        .await;
                    continue;
                }

                let low_notify_for_file = Arc::clone(&low_notify);
                let result = process_in_chunks(
                    Arc::clone(&data_channel),
                    message.binary_rx,
                    move |data_channel, chunk| {
                        let low_notify = Arc::clone(&low_notify_for_file);
                        async move {
                            wait_for_dc_send_window(&data_channel, &low_notify).await;
                            data_channel.send(&chunk).await?;
                            Ok(data_channel)
                        }
                    },
                )
                .await;

                if let Err(e) = result {
                    let _ = error_tx
                        .send(RTCFileError {
                            file_id: message.file_id,
                            error: e.to_string(),
                        })
                        .await;
                    continue;
                }
            }

            wait_buffer_empty(&data_channel).await;

            send_delimiter(&data_channel).await?;

            receive_rx.recv().await;

            Ok(())
        })
    };

    tokio::select! {
        result = &mut send_task => {
            match result {
                Ok(Ok(_)) => tracing::debug!("Sending done."),
                Ok(Err(err)) => {
                    trickle_guard.abort_all();
                    signaling.unsubscribe_candidates(&session_id).await;
                    let _ = peer_connection.close().await;
                    if !connected_flag.load(Ordering::SeqCst) {
                        return Err(anyhow::anyhow!("{err}（{candidate_diag}）"));
                    }
                    return Err(err);
                },
                Err(e) => {
                    trickle_guard.abort_all();
                    signaling.unsubscribe_candidates(&session_id).await;
                    let _ = peer_connection.close().await;
                    tracing::error!("Sending error: {e}");
                    return Err(anyhow::anyhow!("Sending error: {e}"));
                }
            }
        }
        terminal = done_rx.recv() => {
            match terminal {
                Some(PeerTerminalState::Failed(reason)) => {
                    send_task.abort();
                    trickle_guard.abort_all();
                    signaling.unsubscribe_candidates(&session_id).await;
                    let _ = peer_connection.close().await;
                    return Err(anyhow::anyhow!("{reason}（{candidate_diag}）"));
                }
                Some(PeerTerminalState::Disconnected | PeerTerminalState::Closed) | None => {
                    if !connected_flag.load(Ordering::SeqCst) {
                        send_task.abort();
                        trickle_guard.abort_all();
                        signaling.unsubscribe_candidates(&session_id).await;
                        let _ = peer_connection.close().await;
                        return Err(anyhow::anyhow!("P2P/中继连接断开（{candidate_diag}）"));
                    }
                }
            }
        }
    }

    trickle_guard.abort_all();
    signaling.unsubscribe_candidates(&session_id).await;
    let _ = status_tx.send(RTCStatus::Finished).await;
    if let Err(e) = data_channel.close().await {
        tracing::error!("Failed to close data channel: {e}");
    }

    peer_connection.close().await?;

    Ok(())
}

pub async fn accept_offer(
    signaling: &ManagedSignalingConnection,
    ice_servers: Vec<IceServerConfig>,
    offer: &WsServerSdpMessage,
    signing_key: SigningTokenKey,
    expecting_public_key: Option<Box<dyn VerifyingTokenKey + Send>>,
    pin: Option<PinConfig>,
    status_tx: mpsc::Sender<RTCStatus>,
    files_tx: oneshot::Sender<Vec<FileDto>>,
    selected_files_rx: oneshot::Receiver<Option<HashSet<String>>>,
    error_tx: mpsc::Sender<RTCFileError>,
    pin_tx: mpsc::Sender<oneshot::Sender<String>>,
    receiving_tx: mpsc::Sender<RTCFile>,
    mut user_error_tx: mpsc::Receiver<RTCSendFileResponse>,
) -> Result<()> {
    let has_turn = has_turn_server(&ice_servers);
    let (peer_connection, mut done_rx) = create_peer_connection(ice_servers).await?;

    let (data_channel_tx, mut data_channel_rx) =
        mpsc::channel::<(Arc<RTCDataChannel>, mpsc::Receiver<DataChannelMessage>)>(1);

    peer_connection.on_data_channel(Box::new(move |d: Arc<RTCDataChannel>| {
        if d.label() != CHANNEL_LABEL {
            return Box::pin(async {});
        }

        let data_channel_tx = data_channel_tx.clone();
        Box::pin(async move {
            // Register on_message before returning so rtc_dc.handle_open() cannot
            // drop the sender's immediate RTCNonceMessage in read_loop.
            let receive_rx = to_receive_stream(&d, 128);
            let d_clone = Arc::clone(&d);
            d.on_open(Box::new(move || {
                let _ = data_channel_tx.try_send((d_clone, receive_rx));

                Box::pin(async {})
            }));
        })
    }));

    let session_id = offer.session_id.clone();
    let remote_cand_rx = signaling.subscribe_candidates(session_id.clone()).await;
    let mut trickle_guard = TrickleAbortGuard::new();

    let (gather_tracker, local_cand_rx) = attach_ice_candidate_tracker(&peer_connection);
    let remote_desc_sdp = match decode_sdp(&offer.sdp) {
        Ok(s) => s,
        Err(e) => {
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e);
        }
    };
    let remote_desc = match RTCSessionDescription::offer(remote_desc_sdp.clone()) {
        Ok(d) => d,
        Err(e) => {
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e.into());
        }
    };
    if let Err(e) = peer_connection.set_remote_description(remote_desc).await {
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e.into());
    }

    trickle_guard.push(spawn_remote_trickle_task(
        Arc::clone(&peer_connection),
        remote_cand_rx,
    ));

    let answer = match peer_connection.create_answer(None).await {
        Ok(a) => a,
        Err(e) => {
            trickle_guard.abort_all();
            signaling.unsubscribe_candidates(&session_id).await;
            let _ = peer_connection.close().await;
            return Err(e.into());
        }
    };

    let mut gather_complete = peer_connection.gathering_complete_promise().await;
    if let Err(e) = peer_connection.set_local_description(answer).await {
        trickle_guard.abort_all();
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e.into());
    }
    wait_for_ice_gathering(&mut gather_complete, &gather_tracker, has_turn).await;

    let Some(local_description) = peer_connection.local_description().await else {
        trickle_guard.abort_all();
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(anyhow::anyhow!("generate local_description failed!"));
    };

    let candidate_diag = format_candidate_diag(&local_description.sdp, &remote_desc_sdp);
    tracing::info!("WebRTC SDP answered ({candidate_diag})");

    if let Err(e) = signaling
        .send_answer(
            session_id.clone(),
            offer.peer.id,
            encode_sdp(&local_description.sdp),
        )
        .await
    {
        trickle_guard.abort_all();
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e);
    }

    trickle_guard.push(spawn_local_trickle_task(
        ManagedSignalingSender {
            tx: signaling.sender_clone(),
        },
        session_id.clone(),
        offer.peer.id,
        local_description.sdp.clone(),
        local_cand_rx,
    ));

    if let Err(e) = status_tx.send(RTCStatus::SdpExchanged).await {
        trickle_guard.abort_all();
        signaling.unsubscribe_candidates(&session_id).await;
        let _ = peer_connection.close().await;
        return Err(e.into());
    }

    let connected_flag = Arc::new(AtomicBool::new(false));
    let mut receive_task = {
        let status_tx = status_tx.clone();
        let connected_flag = Arc::clone(&connected_flag);
        tokio::spawn(async move {
            let (data_channel, mut receive_rx) = tokio::time::timeout(
                CONNECT_TIMEOUT,
                async {
                    let Some((data_channel, mut receive_rx)) = data_channel_rx.recv().await else {
                        return Err::<_, anyhow::Error>(anyhow::anyhow!("Data channel not found"));
                    };

                    tracing::debug!("Data channel opened. Exchanging nonce...");

                    // Nonce exchange
                    let nonce = {
                        let mut remote_nonce = receive_nonce(&mut receive_rx).await?;

                        let mut local_nonce = crypto::nonce::generate_nonce();
                        data_channel
                            .send_text(&serde_json::to_string(&RTCNonceMessage {
                                nonce: base64::encode(&local_nonce),
                            })?)
                            .await
                            .map_err(|e| anyhow::anyhow!("Failed to send nonce: {e}"))?;

                        // Final nonce: sender_nonce || receiver_nonce
                        remote_nonce.append(&mut local_nonce);
                        remote_nonce
                    };

                    tracing::debug!("Nonce exchanged. Exchanging token...");

                    // Token exchange
                    let remote_token = match receive_rx.recv().await {
                        Some(msg) => {
                            if !msg.is_string {
                                return Err(anyhow::anyhow!("Expected string message"));
                            }

                            serde_json::from_slice::<RTCTokenRequest>(&msg.data)?.token
                        }
                        None => {
                            return Err(anyhow::anyhow!("Failed to receive token"));
                        }
                    };

                    if let Some(expecting_public_key) = expecting_public_key {
                        // Optionally, verify the token signature
                        if !crypto::token::verify_token_nonce(&*expecting_public_key, &remote_token, &nonce)
                        {
                            data_channel
                                .send_text(&serde_json::to_string(&RTCTokenResponse::InvalidSignature)?)
                                .await?;
                            wait_buffer_empty(&data_channel).await;
                            return Err(anyhow::anyhow!("Invalid token signature or nonce"));
                        }
                        tracing::debug!("Token signature verified.");
                    }

                    {
                        let local_token = crypto::token::generate_token_nonce(&signing_key, &nonce)
                            .map_err(|e| anyhow::anyhow!("Failed to generate token: {e}"))?;

                        data_channel
                            .send_text(&serde_json::to_string(&match pin {
                                Some(_) => RTCTokenResponse::PinRequired { token: local_token },
                                None => RTCTokenResponse::Ok { token: local_token },
                            })?)
                            .await
                            .map_err(|e| anyhow::anyhow!("Failed to send token: {e}"))?;
                    }

                    Ok((data_channel, receive_rx))
                },
            )
            .await
            .map_err(|_| {
                anyhow::anyhow!(
                    "建立 P2P/中继数据通道超时（{}秒）",
                    CONNECT_TIMEOUT.as_secs()
                )
            })??;

            if let Some(pin) = &pin {
                tracing::debug!("PIN required. Challenging...");
                verify_pin(
                    pin,
                    &data_channel,
                    &status_tx,
                    &mut receive_rx,
                    false,
                    |data_channel, result| {
                        let data_channel = Arc::clone(&data_channel);
                        async move {
                            data_channel
                                .send_text(&serde_json::to_string(&match result {
                                    VerifyPinResult::PinRequired => {
                                        RTCPinReceivingResponse::PinRequired
                                    }
                                    VerifyPinResult::TooManyAttempts => {
                                        RTCPinReceivingResponse::TooManyAttempts
                                    }
                                })?)
                                .await?;
                            Ok(())
                        }
                    },
                )
                .await?;

                data_channel
                    .send_text(
                        serde_json::to_string(&RTCPinReceivingResponse::Ok)
                            .expect("Failed to serialize"),
                    )
                    .await?;

                tracing::debug!("PIN challenge done.");
            }

            tracing::debug!("Waiting for sender PIN status...");

            let pin_response = {
                let bytes = receive_string_from_chunks(&mut receive_rx).await;
                let parsed: RTCPinSendingResponse =
                    serde_json::from_slice(&*bytes).map_err(|e| {
                        anyhow::anyhow!("Failed to deserialize file list response: {e}")
                    })?;
                parsed
            };

            let file_list = match pin_response {
                RTCPinSendingResponse::Ok { files } => files,
                RTCPinSendingResponse::PinRequired => {
                    tracing::debug!("PIN challenge by sender... (I need to send correct PIN)");
                    let result = handle_pin::<Vec<FileDto>>(
                        &data_channel,
                        &status_tx,
                        &pin_tx,
                        &mut receive_rx,
                        true,
                        |data| {
                            let Ok(pin_res) =
                                serde_json::from_slice::<RTCPinSendingResponse>(&data)
                            else {
                                return ChallengePinResult::ParseError(anyhow::anyhow!(
                                    "Failed to parse pin response"
                                ));
                            };
                            match pin_res {
                                RTCPinSendingResponse::Ok { files } => {
                                    ChallengePinResult::Ok(files)
                                }
                                RTCPinSendingResponse::PinRequired => {
                                    ChallengePinResult::PinRequired
                                }
                                RTCPinSendingResponse::TooManyAttempts => {
                                    ChallengePinResult::TooManyAttempts
                                }
                            }
                        },
                    )
                    .await?;

                    result
                }
                RTCPinSendingResponse::TooManyAttempts => {
                    let _ = status_tx
                        .send(RTCStatus::Error(
                            "Unexpected TooManyAttempts response".to_owned(),
                        ))
                        .await;
                    return Err(anyhow::anyhow!("Unexpected TooManyAttempts response"));
                }
            };

            connected_flag.store(true, Ordering::SeqCst);
            status_tx.send(RTCStatus::Connected).await?;

            tracing::debug!("Received file list.");

            files_tx
                .send(file_list.clone())
                .map_err(|_| anyhow::anyhow!("Failed to send file list"))?;

            // Init: Receive user selection
            let Ok(selected_files) = selected_files_rx.await else {
                return Ok(());
            };

            let Some(selected_files) = selected_files else {
                // Declined by the user
                send_string_in_chunks(
                    Arc::clone(&data_channel),
                    serde_json::to_string(&RTCFileListResponse::Declined)?,
                    |data_channel, chunk| async move {
                        data_channel.send(&chunk).await?;
                        Ok(data_channel)
                    },
                )
                .await?;

                send_delimiter(&data_channel).await?;

                return Ok(());
            };

            let file_tokens = selected_files
                .into_iter()
                .map(|file_id| {
                    let token = Uuid::new_v4().to_string();
                    (file_id, token)
                })
                .collect::<HashMap<String, String>>();

            send_string_in_chunks(
                Arc::clone(&data_channel),
                serde_json::to_string(&RTCFileListResponse::Ok {
                    files: file_tokens.clone(),
                })?,
                |data_channel, chunk| async move {
                    data_channel.send(&chunk).await?;
                    Ok(data_channel)
                },
            )
            .await?;

            send_delimiter(&data_channel).await?;

            tracing::debug!("Sent file tokens.");

            // Receive files
            let mut file_state: Option<RTCFileState> = None;
            while let Some(msg) = receive_rx.recv().await {
                if msg.is_string {
                    // End of last file
                    let last_file_id = file_state.as_ref().map(|s| s.file_id.clone());
                    file_state = None;

                    if let Some(last_file_id) = last_file_id {
                        let error = match user_error_tx.recv().await {
                            Some(result) => {
                                if result.success {
                                    None
                                } else {
                                    Some(result.error.map_or("Unknown error".to_string(), |e| e))
                                }
                            }
                            None => Some("Failed to receive file result".to_string()),
                        };

                        data_channel
                            .send_text(serde_json::to_string(&RTCSendFileResponse {
                                id: last_file_id,
                                success: error.is_none(),
                                error,
                            })?)
                            .await?;

                        if is_delimiter(&msg) {
                            // End of all files

                            // Wait for the last status to be sent
                            let _ = tokio::time::timeout(Duration::from_secs(5), async {
                                wait_buffer_empty(&data_channel).await;
                            })
                            .await;

                            break;
                        }
                    }

                    let header: RTCSendFileHeaderRequest = serde_json::from_slice(&msg.data)?;
                    match file_tokens.get(&header.id) {
                        Some(entry) => {
                            if header.token != *entry {
                                let _ = error_tx
                                    .send(RTCFileError {
                                        file_id: header.id,
                                        error: "Invalid token".to_string(),
                                    })
                                    .await;
                                continue;
                            }
                        }
                        None => {
                            let _ = error_tx
                                .send(RTCFileError {
                                    file_id: header.id,
                                    error: "File not found".to_string(),
                                })
                                .await;
                            continue;
                        }
                    }

                    let (tx, rx) = mpsc::channel::<Bytes>(64);

                    let size = {
                        let entry = file_list.iter().find(|f| f.id == header.id);
                        match entry {
                            Some(file) => file.size,
                            None => {
                                let _ = error_tx
                                    .send(RTCFileError {
                                        file_id: header.id,
                                        error: "Expected size to be available".to_string(),
                                    })
                                    .await;
                                continue;
                            }
                        }
                    };

                    file_state = Some(RTCFileState {
                        file_id: header.id.clone(),
                        size,
                        received: 0,
                        binary_tx: tx,
                    });

                    let _ = receiving_tx
                        .send(RTCFile {
                            file_id: header.id.clone(),
                            binary_rx: rx,
                        })
                        .await;
                } else {
                    // publish binary data
                    match &mut file_state {
                        Some(state) => {
                            state.received = state.received + msg.data.len() as u64;
                            if state.received > state.size {
                                // Sender transmitted more bytes than declared. Interrupt early
                                // to avoid writing a corrupt/oversized file.
                                let _ = error_tx
                                    .send(RTCFileError {
                                        file_id: state.file_id.clone(),
                                        error: format!(
                                            "Received more bytes than expected (expected {}, got {})",
                                            state.size, state.received
                                        ),
                                    })
                                    .await;

                                // Drop the state so the app-side receiver is closed and no
                                // further binaries for this file are forwarded.
                                file_state = None;
                                continue;
                            }

                            state.binary_tx.send(msg.data).await?;
                        }
                        None => {
                            let _ = error_tx
                                .send(RTCFileError {
                                    file_id: "unknown".to_string(),
                                    error: "Received binary data without a header".to_string(),
                                })
                                .await;
                        }
                    }
                }
            }

            Ok(())
        })
    };

    tokio::select! {
        result = &mut receive_task => {
            match result {
                Ok(Ok(_)) => tracing::debug!("Receiving done."),
                Ok(Err(err)) => {
                    trickle_guard.abort_all();
                    signaling.unsubscribe_candidates(&session_id).await;
                    let _ = peer_connection.close().await;
                    if !connected_flag.load(Ordering::SeqCst) {
                        return Err(anyhow::anyhow!("{err}（{candidate_diag}）"));
                    }
                    return Err(err);
                },
                Err(e) => {
                    trickle_guard.abort_all();
                    signaling.unsubscribe_candidates(&session_id).await;
                    let _ = peer_connection.close().await;
                    tracing::error!("Receiving error: {e}");
                    return Err(anyhow::anyhow!("Receiving error: {e}"));
                }
            }
        }
        terminal = done_rx.recv() => {
            match terminal {
                Some(PeerTerminalState::Failed(reason)) => {
                    receive_task.abort();
                    trickle_guard.abort_all();
                    signaling.unsubscribe_candidates(&session_id).await;
                    let _ = peer_connection.close().await;
                    return Err(anyhow::anyhow!("{reason}（{candidate_diag}）"));
                }
                Some(PeerTerminalState::Disconnected | PeerTerminalState::Closed) | None => {
                    if !connected_flag.load(Ordering::SeqCst) {
                        receive_task.abort();
                        trickle_guard.abort_all();
                        signaling.unsubscribe_candidates(&session_id).await;
                        let _ = peer_connection.close().await;
                        return Err(anyhow::anyhow!("P2P/中继连接断开（{candidate_diag}）"));
                    }
                    tracing::debug!("Peer connection remotely closed.");
                }
            }
        }
    }

    trickle_guard.abort_all();
    signaling.unsubscribe_candidates(&session_id).await;
    let _ = status_tx.send(RTCStatus::Finished).await;
    peer_connection.close().await?;

    Ok(())
}

async fn create_peer_connection(
    ice_servers: Vec<IceServerConfig>,
) -> Result<(Arc<RTCPeerConnection>, mpsc::Receiver<PeerTerminalState>)> {
    let mut setting_engine = SettingEngine::default();
    setting_engine.set_ip_filter(Box::new(is_usable_ice_ip));
    setting_engine.set_srflx_acceptance_min_wait(Some(Duration::from_millis(50)));
    setting_engine.set_prflx_acceptance_min_wait(Some(Duration::from_millis(100)));
    setting_engine.set_relay_acceptance_min_wait(Some(Duration::from_millis(250)));
    setting_engine.set_dtls_replay_protection_window(256);

    let api = APIBuilder::new()
        .with_setting_engine(setting_engine)
        .build();

    let config = RTCConfiguration {
        ice_servers: to_rtc_ice_servers(ice_servers),
        ..Default::default()
    };

    let peer_connection = api.new_peer_connection(config).await?;

    let (done_tx, done_rx) = mpsc::channel::<PeerTerminalState>(4);

    let pc_done_tx = done_tx.clone();
    peer_connection.on_peer_connection_state_change(Box::new(move |s: RTCPeerConnectionState| {
        tracing::debug!("WebRTC peer connection state changed: {s}");
        match s {
            RTCPeerConnectionState::Failed => {
                let _ = pc_done_tx.try_send(PeerTerminalState::Failed("ICE/DTLS 连接失败"));
            }
            RTCPeerConnectionState::Disconnected => {
                let _ = pc_done_tx.try_send(PeerTerminalState::Disconnected);
            }
            RTCPeerConnectionState::Closed => {
                let _ = pc_done_tx.try_send(PeerTerminalState::Closed);
            }
            _ => {}
        }
        Box::pin(async {})
    }));

    peer_connection.on_ice_connection_state_change(Box::new(move |s: RTCIceConnectionState| {
        tracing::debug!("WebRTC ICE connection state changed: {s}");
        if s == RTCIceConnectionState::Failed {
            let _ = done_tx.try_send(PeerTerminalState::Failed("ICE 打洞/中继失败"));
        }
        Box::pin(async {})
    }));

    Ok((Arc::new(peer_connection), done_rx))
}

async fn receive_nonce(receive_rx: &mut mpsc::Receiver<DataChannelMessage>) -> Result<Vec<u8>> {
    let remote_nonce = match receive_rx.recv().await {
        Some(msg) => {
            if !msg.is_string {
                return Err(anyhow::anyhow!("Expected string message"));
            }

            let nonce_msg: RTCNonceMessage = serde_json::from_slice(&msg.data)?;
            let remote_nonce = base64::decode(&nonce_msg.nonce)
                .map_err(|e| anyhow::anyhow!("Failed to decode remote nonce: {e}"))?;

            if !crypto::nonce::validate_nonce(&remote_nonce) {
                return Err(anyhow::anyhow!("Invalid remote nonce"));
            }

            remote_nonce
        }
        None => {
            return Err(anyhow::anyhow!("Failed to receive nonce"));
        }
    };

    Ok(remote_nonce)
}

enum ChallengePinResult<T> {
    Ok(T),
    PinRequired,
    TooManyAttempts,
    ParseError(anyhow::Error),
}

async fn handle_pin<T>(
    data_channel: &Arc<RTCDataChannel>,
    status_tx: &mpsc::Sender<RTCStatus>,
    pin_tx: &mpsc::Sender<oneshot::Sender<String>>,
    receive_rx: &mut mpsc::Receiver<DataChannelMessage>,
    receive_in_chunks: bool,
    parse_response: fn(Bytes) -> ChallengePinResult<T>,
) -> Result<T> {
    loop {
        status_tx.send(RTCStatus::PinRequired).await?;
        let (new_pin_tx, new_pin_rx) = oneshot::channel::<String>();

        if pin_tx.send(new_pin_tx).await.is_err() {
            return Err(anyhow::anyhow!("Failed to send PIN request"));
        }

        let Ok(pin) = new_pin_rx.await else {
            return Err(anyhow::anyhow!("PIN required but not provided"));
        };

        data_channel
            .send_text(&serde_json::to_string(&RTCPinMessage { pin })?)
            .await?;

        let bytes = match receive_in_chunks {
            true => receive_string_from_chunks(receive_rx).await,
            false => {
                let Some(init_status) = receive_rx.recv().await else {
                    return Err(anyhow::anyhow!("Failed to receive initial message"));
                };

                if !init_status.is_string {
                    return Err(anyhow::anyhow!("Expected string message"));
                }

                init_status.data
            }
        };

        let pin_res = parse_response(bytes);
        match pin_res {
            ChallengePinResult::Ok(result) => {
                return Ok(result);
            }
            ChallengePinResult::PinRequired => {
                continue;
            }
            ChallengePinResult::TooManyAttempts => {
                status_tx.send(RTCStatus::TooManyAttempts).await?;
                return Err(anyhow::anyhow!("Too many requests"));
            }
            ChallengePinResult::ParseError(e) => {
                return Err(e);
            }
        }
    }
}

#[derive(Debug)]
enum VerifyPinResult {
    PinRequired,
    TooManyAttempts,
}

async fn verify_pin<F, Fut>(
    pin_config: &PinConfig,
    data_channel: &Arc<RTCDataChannel>,
    status_tx: &mpsc::Sender<RTCStatus>,
    receive_rx: &mut mpsc::Receiver<DataChannelMessage>,
    mut send_initial_notice: bool,
    send_result: F,
) -> Result<()>
where
    F: Fn(&Arc<RTCDataChannel>, VerifyPinResult) -> Fut,
    Fut: Future<Output = Result<()>>,
{
    status_tx.send(RTCStatus::PinRequired).await?;

    let mut remote_pin = "".to_string();
    let mut pin_try = 0u8;

    loop {
        if remote_pin == pin_config.pin {
            return Ok(());
        }

        if pin_try >= pin_config.max_tries {
            let _ = tokio::time::timeout(Duration::from_secs(5), async {
                let _ = send_result(&data_channel, VerifyPinResult::TooManyAttempts).await;

                wait_buffer_empty(&data_channel).await;
            })
            .await;

            status_tx.send(RTCStatus::TooManyAttempts).await?;

            return Err(anyhow::anyhow!("Too many requests"));
        }

        if send_initial_notice || pin_try > 0 {
            send_initial_notice = false;
            send_result(&data_channel, VerifyPinResult::PinRequired).await?;
        }

        remote_pin = match receive_rx.recv().await {
            Some(msg) => {
                let pin_req: RTCPinMessage = serde_json::from_slice(&msg.data)?;
                pin_req.pin
            }
            None => {
                return Err(anyhow::anyhow!("Failed to receive pin"));
            }
        };

        pin_try += 1;
    }
}

fn encode_sdp(s: &str) -> String {
    let mut e = ZlibEncoder::new(Vec::new(), flate2::Compression::best());
    e.write_all(s.as_bytes())
        .map_err(|e| anyhow::anyhow!("Failed to compress SDP: {e}"))
        .unwrap();
    let compressed = e
        .finish()
        .map_err(|e| anyhow::anyhow!("Failed to finish compression of SDP: {e}"))
        .unwrap();
    base64::encode(&compressed)
}

fn decode_sdp(s: &str) -> Result<String> {
    let decoded_data =
        base64::decode(s).map_err(|e| anyhow::anyhow!("Base64 decode of SDP failed: {e}"))?;
    let mut d = ZlibDecoder::new(&*decoded_data);
    let mut result = String::new();
    d.read_to_string(&mut result)
        .map_err(|e| anyhow::anyhow!("Failed to decompress SDP: {e}"))?;
    Ok(result)
}

async fn send_delimiter(data_channel: &Arc<RTCDataChannel>) -> Result<()> {
    // Somehow, empty messages are not received by the other peer, so we send a non-empty message
    data_channel.send_text("0".to_string()).await?;
    Ok(())
}

fn is_delimiter(msg: &DataChannelMessage) -> bool {
    msg.is_string && msg.data.len() <= 1
}

async fn wait_buffer_empty(data_channel: &Arc<RTCDataChannel>) {
    while data_channel.buffered_amount().await != 0 {
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

const CHUNK_SIZE: usize = 60 * 1024; // 60 KiB (< DATA_CHANNEL_BUFFER_SIZE = 65535)

/// Process incoming data in chunks of CHUNK_SIZE
/// The callback returns the same data_channel to avoid re-creating or lifetime issues.
/// Note: You need to send the delimiter (or any other string) after the last chunk.
pub async fn process_in_chunks<T, F, Fut>(
    mut data_channel: T,
    mut rx: mpsc::Receiver<Bytes>,
    mut callback: F,
) -> Result<()>
where
    F: FnMut(T, Bytes) -> Fut,
    Fut: Future<Output = Result<T>>,
{
    let mut buffer = BytesMut::with_capacity(CHUNK_SIZE);

    while let Some(data) = rx.recv().await {
        buffer.extend_from_slice(&data);

        while buffer.len() >= CHUNK_SIZE {
            let chunk = buffer.split_to(CHUNK_SIZE).freeze();

            // Process the chunk, reuse the data_channel
            data_channel = callback(data_channel, chunk).await?;
        }
    }

    // After the channel is closed, if there's leftover data, handle it as needed:
    if !buffer.is_empty() {
        callback(data_channel, buffer.freeze()).await?;
    }

    Ok(())
}

/// Convenience function for `process_in_chunks` that processes a string in chunks.
/// Note: You need to send the delimiter (or any other string) after the last chunk.
pub async fn send_string_in_chunks<T, F, Fut>(
    data_channel: T,
    string: String,
    callback: F,
) -> Result<()>
where
    F: FnMut(T, Bytes) -> Fut,
    Fut: Future<Output = Result<T>>,
{
    let (tx, rx) = mpsc::channel(1);

    tokio::spawn(async move {
        let _ = tx.send(Bytes::from(string)).await;
    });

    process_in_chunks(data_channel, rx, callback).await
}

async fn receive_string_from_chunks(receive_rx: &mut mpsc::Receiver<DataChannelMessage>) -> Bytes {
    let mut buffer = BytesMut::new();
    while let Some(msg) = receive_rx.recv().await {
        if msg.is_string {
            break;
        }

        buffer.extend_from_slice(&msg.data);
    }

    buffer.freeze()
}

fn to_receive_stream(
    data_channel: &Arc<RTCDataChannel>,
    buffer: usize,
) -> mpsc::Receiver<DataChannelMessage> {
    let (tx, rx) = mpsc::channel(buffer);

    data_channel.on_message(Box::new(move |msg: DataChannelMessage| {
        let tx = tx.clone();
        Box::pin(async move {
            let _ = tx.send(msg).await;
        })
    }));

    rx
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_chunk_size_within_datachannel_limit() {
        assert!(CHUNK_SIZE < u16::MAX as usize);
        assert!(CHUNK_SIZE >= 32 * 1024);
    }

    #[test]
    fn test_is_usable_ice_ip() {
        assert!(is_usable_ice_ip("192.168.1.10".parse().unwrap()));
        assert!(is_usable_ice_ip("10.0.0.5".parse().unwrap()));
        assert!(is_usable_ice_ip("114.114.114.114".parse().unwrap()));
        assert!(is_usable_ice_ip("2409:8a00::1".parse().unwrap()));

        assert!(!is_usable_ice_ip("0.0.0.0".parse().unwrap()));
        assert!(!is_usable_ice_ip("::".parse().unwrap()));
        assert!(!is_usable_ice_ip("127.0.0.1".parse().unwrap()));
        assert!(!is_usable_ice_ip("::1".parse().unwrap()));
        assert!(!is_usable_ice_ip("169.254.1.2".parse().unwrap()));
        assert!(!is_usable_ice_ip("198.18.0.1".parse().unwrap()));
        assert!(!is_usable_ice_ip("198.19.255.254".parse().unwrap()));
        assert!(!is_usable_ice_ip("fe80::1".parse().unwrap()));
        assert!(!is_usable_ice_ip("224.0.0.1".parse().unwrap()));
        assert!(!is_usable_ice_ip("ff02::1".parse().unwrap()));
        assert!(!is_usable_ice_ip("255.255.255.255".parse().unwrap()));
    }

    #[tokio::test]
    async fn test_wait_for_ice_gathering_early_exits_after_srflx() {
        // Case 1: early exit once srflx arrives and !has_turn (well before hard timeout).
        let (_gather_tx, mut gather_rx) = mpsc::channel::<()>(1);
        let tracker = IceGatherTracker::new();
        let tracker_notify = Arc::clone(&tracker);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            tracker_notify.record(RTCIceCandidateType::Srflx);
        });
        let start = tokio::time::Instant::now();
        wait_for_ice_gathering_with_timeouts(
            &mut gather_rx,
            &tracker,
            false,
            Duration::from_secs(5),
            Duration::from_millis(80),
        )
        .await;
        assert!(start.elapsed() < Duration::from_secs(2));

        // Case 2: immediate return when gather_complete resolves.
        let (gather_tx2, mut gather_rx2) = mpsc::channel::<()>(1);
        let tracker2 = IceGatherTracker::new();
        drop(gather_tx2);
        let start2 = tokio::time::Instant::now();
        wait_for_ice_gathering_with_timeouts(
            &mut gather_rx2,
            &tracker2,
            true,
            Duration::from_secs(5),
            Duration::from_secs(2),
        )
        .await;
        assert!(start2.elapsed() < Duration::from_millis(500));
    }

    #[test]
    fn test_summarize_sdp_candidates() {
        let sdp = "\
v=0
a=candidate:1 1 UDP 2122260223 192.168.1.2 50000 typ host
a=candidate:2 1 UDP 2122260223 10.0.0.2 50001 typ host
a=candidate:3 1 UDP 1686052607 1.2.3.4 50002 typ srflx raddr 192.168.1.2 rport 50000
a=candidate:4 1 UDP 41885439 5.6.7.8 49152 typ relay raddr 1.2.3.4 rport 50002
a=candidate:5 1 UDP 41885439 5.6.7.8 49153 typ relay raddr 1.2.3.4 rport 50003
";
        assert_eq!(summarize_sdp_candidates(sdp), (2, 1, 2));
        let diag = format_candidate_diag(sdp, "v=0\na=candidate:1 1 UDP 1 10.0.0.3 1234 typ host\n");
        assert!(diag.contains("本端候选 host=2/srflx=1/relay=2"));
        assert!(diag.contains("对端候选 host=1/srflx=0/relay=0"));
    }

    #[tokio::test]
    async fn test_create_peer_connection_reports_closed_state() {
        let (pc, mut done_rx) = create_peer_connection(vec![]).await.unwrap();
        pc.close().await.unwrap();
        let state = tokio::time::timeout(Duration::from_secs(2), done_rx.recv())
            .await
            .expect("timed out waiting for closed state");
        assert_eq!(state, Some(PeerTerminalState::Closed));
    }

    #[test]
    fn test_to_rtc_ice_servers_stun_and_turn() {
        let converted = to_rtc_ice_servers(vec![
            IceServerConfig {
                urls: vec!["stun:stun.l.google.com:19302".to_string()],
                username: None,
                credential: None,
            },
            IceServerConfig {
                urls: vec!["turn:turn.example.com:3478".to_string()],
                username: Some("rmsend".to_string()),
                credential: Some("secret".to_string()),
            },
            IceServerConfig {
                urls: vec![],
                username: None,
                credential: None,
            },
        ]);

        assert_eq!(converted.len(), 2);
        assert_eq!(converted[0].urls, vec!["stun:stun.l.google.com:19302"]);
        assert_eq!(converted[0].username, "");
        assert_eq!(converted[0].credential, "");
        assert_eq!(converted[1].urls, vec!["turn:turn.example.com:3478"]);
        assert_eq!(converted[1].username, "rmsend");
        assert_eq!(converted[1].credential, "secret");
    }

    #[tokio::test]
    async fn test_process_in_chunks() {
        let (tx, rx) = mpsc::channel(16);

        tokio::spawn(async move {
            let mut test_vec = vec![0; CHUNK_SIZE * 2 + 5];
            test_vec[CHUNK_SIZE..CHUNK_SIZE * 2]
                .iter_mut()
                .for_each(|x| *x = 1);
            test_vec[CHUNK_SIZE * 2..].iter_mut().for_each(|x| *x = 2);
            tx.send(Bytes::from(test_vec)).await.unwrap();
        });

        let mut chunks = Vec::new();

        let result = process_in_chunks(0, rx, |_, chunk| {
            chunks.push(chunk);
            async { Ok(0) }
        })
        .await;

        assert!(result.is_ok());
        assert_eq!(chunks.len(), 3);
        assert_eq!(chunks[0].len(), CHUNK_SIZE);
        assert_eq!(chunks[1].len(), CHUNK_SIZE);
        assert_eq!(chunks[2].len(), 5);

        assert_eq!(chunks[0].iter().all(|x| *x == 0), true);
        assert_eq!(chunks[1].iter().all(|x| *x == 1), true);
        assert_eq!(chunks[2].iter().all(|x| *x == 2), true);
    }

    #[test]
    fn rtc_file_list_response_encoding() {
        let response = RTCFileListResponse::Pair {
            public_key: "123".to_string(),
        };

        let encoded = serde_json::to_string_pretty(&response).unwrap();

        assert_eq!(
            encoded,
            r#"{
  "status": "PAIR",
  "publicKey": "123"
}"#
        );

        let decoded: RTCFileListResponse = serde_json::from_str(&encoded).unwrap();

        assert_eq!(response, decoded);
    }
}
