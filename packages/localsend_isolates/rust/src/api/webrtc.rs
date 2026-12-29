use crate::frb_generated::StreamSink;
use bytes::Bytes;
use flutter_rust_bridge::{DartFnFuture, frb};
use localsend::crypto::token::SigningTokenKey;
use localsend::model::discovery::DeviceType;
use localsend::model::transfer::FileDto;
pub use localsend::webrtc::signaling::{
    ChannelAuth, ChannelMessageKind, ClientInfo, ClientInfoWithoutId, ManagedSignalingConnection,
    SignalingConnection, WsClientRelayTextMessage, WsServerIceCandidateMessage, WsServerMessage,
    WsServerRelayTextMessage, WsServerSdpMessage,
};
pub use localsend::webrtc::webrtc::{
    IceServerConfig, PinConfig, RTCFile, RTCFileError, RTCSendFileResponse, RTCStatus,
};
use std::collections::HashSet;
use std::sync::Arc;
use tokio::io::AsyncWriteExt;
use tokio::sync::{Mutex, mpsc, oneshot};
use uuid::Uuid;

pub struct ProposingClientInfo {
    pub alias: String,
    pub version: String,
    pub device_model: Option<String>,
    pub device_type: Option<DeviceType>,
    /// Optional stable device token (e.g. certificate SHA-256 fingerprint).
    /// When omitted, a signed timestamped token is generated from the Ed25519 key.
    pub token: Option<String>,
}

impl ProposingClientInfo {
    fn sign(&self, signing_key: &SigningTokenKey) -> anyhow::Result<ClientInfoWithoutId> {
        let token = match self.token.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            Some(stable) => stable.to_string(),
            None => localsend::crypto::token::generate_token_timestamp(signing_key)?,
        };
        Ok(ClientInfoWithoutId {
            alias: self.alias.clone(),
            version: self.version.clone(),
            device_model: self.device_model.clone(),
            device_type: self.device_type.clone(),
            token,
        })
    }
}

pub async fn connect(
    sink: StreamSink<WsServerMessage>,
    uri: String,
    info: ProposingClientInfo,
    private_key: String,
    on_connection: impl Fn(LsSignalingConnection) -> DartFnFuture<()>,
) {
    let cancel_token = crate::api::cancel::create_cancellation_token();
    connect_with_channel(sink, uri, info, private_key, None, &cancel_token, on_connection).await;
}

/// Result of testing connectivity and optional access token auth for a signaling server.
pub struct RsSignalingProbeResult {
    pub ok: bool,
    pub status_code: Option<u16>,
    pub latency_ms: u32,
    pub message: String,
}

/// Tests WebSocket reachability and optional `SERVER_ACCESS_TOKEN` auth without keeping a session open.
pub async fn probe_signaling_server(
    uri: String,
    server_token: Option<String>,
) -> RsSignalingProbeResult {
    let result = localsend::webrtc::signaling::probe_signaling_server(
        &uri,
        server_token.as_deref(),
    )
    .await;
    RsSignalingProbeResult {
        ok: result.ok,
        status_code: result.status_code,
        latency_ms: result.latency_ms,
        message: result.message,
    }
}

pub async fn connect_with_channel(
    sink: StreamSink<WsServerMessage>,
    uri: String,
    info: ProposingClientInfo,
    private_key: String,
    channel: Option<ChannelAuth>,
    cancel_token: &crate::api::cancel::RsCancellationToken,
    on_connection: impl Fn(LsSignalingConnection) -> DartFnFuture<()>,
) {
    connect_with_channel_owner(sink, uri, info, private_key, channel, None, None, cancel_token, on_connection).await
}

/// Like `connect_with_channel`, with optional control-plane owner credentials
/// `(owner_device_id, owner_device_private_key_pem)` for signed owner headers.
pub async fn connect_with_channel_owner(
    sink: StreamSink<WsServerMessage>,
    uri: String,
    info: ProposingClientInfo,
    private_key: String,
    channel: Option<ChannelAuth>,
    owner_device_id: Option<String>,
    owner_device_private_key_pem: Option<String>,
    cancel_token: &crate::api::cancel::RsCancellationToken,
    on_connection: impl Fn(LsSignalingConnection) -> DartFnFuture<()>,
) {
    let signing_key = match localsend::crypto::token::parse_private_key(&private_key) {
        Ok(key) => key,
        Err(err) => {
            let _ = sink.add_error(anyhow::anyhow!(
                "Invalid private key (len={}): {err}",
                private_key.len()
            ));
            return;
        }
    };

    let Ok(client_info) = info.sign(&signing_key) else {
        let _ = sink.add_error(anyhow::anyhow!("Invalid client info"));
        return;
    };

    let owner_pair: Option<(&str, &str)> = match (
        owner_device_id.as_deref(),
        owner_device_private_key_pem.as_deref(),
    ) {
        (Some(d), Some(k)) if !d.is_empty() && !k.is_empty() => Some((d, k)),
        _ => None,
    };

    let connection = tokio::select! {
        _ = cancel_token.inner.cancelled() => {
            return;
        }
        result = SignalingConnection::connect_with_owner_channel(uri, &client_info, channel.as_ref(), owner_pair) => {
            match result {
                Ok(connection) => connection,
                Err(e) => {
                    let _ = sink.add_error(e.to_string());
                    return;
                }
            }
        }
    };

    let (managed_connection, mut rx) = connection.start_listener();
    on_connection(LsSignalingConnection {
        inner: Arc::new(managed_connection),
    })
    .await;

    loop {
        tokio::select! {
            _ = cancel_token.inner.cancelled() => {
                break;
            }
            message = rx.recv() => {
                let Some(message) = message else {
                    break;
                };
                if sink.add(message).is_err() {
                    break;
                }
            }
        }
    }
}

/// Connects to the dedicated control-plane push WebSocket (`/rmsend/v1/owner-sub/ws`)
/// as an authenticated owner device. Emits typed [WsServerMessage] notifications
/// (`ConfigChanged`, `DeviceRequest`, `DeviceChanged`, `DeviceRevoked`, `ControlHello`).
pub async fn connect_control_push(
    sink: StreamSink<WsServerMessage>,
    uri: String,
    device_id: String,
    private_key_pem: String,
    cancel_token: &crate::api::cancel::RsCancellationToken,
) {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as WsTungMessage};

    let ws_path = uri
        .split_once("://")
        .map(|(_, rest)| rest)
        .and_then(|rest| rest.find('/').map(|idx| rest[idx..].to_string()))
        .unwrap_or_else(|| "/rmsend/v1/owner-sub/ws".to_string());

    let mut request = match IntoClientRequest::into_client_request(&uri) {
        Ok(r) => r,
        Err(e) => {
            let _ = sink.add_error(anyhow::anyhow!("Invalid control push URI: {e}"));
            return;
        }
    };
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let canonical = format!(
        "rmsend-auth-v1\nGET\n{ws_path}\n{}\n{ts}",
        localsend::crypto::hash::sha256_hex(b"")
    );
    let Ok(sig_bytes) = localsend::crypto::token::sign_message(&private_key_pem, canonical.as_bytes()) else {
        let _ = sink.add_error(anyhow::anyhow!("Invalid device private key"));
        return;
    };
    use base64::Engine as _;
    let sig_b64 = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(sig_bytes);
    let headers = request.headers_mut();
    if let (Ok(d), Ok(t), Ok(s)) = (
        tokio_tungstenite::tungstenite::http::header::HeaderValue::from_str(&device_id),
        tokio_tungstenite::tungstenite::http::header::HeaderValue::from_str(&ts.to_string()),
        tokio_tungstenite::tungstenite::http::header::HeaderValue::from_str(&sig_b64),
    ) {
        headers.insert(tokio_tungstenite::tungstenite::http::header::HeaderName::from_static("x-rmsend-device"), d);
        headers.insert(tokio_tungstenite::tungstenite::http::header::HeaderName::from_static("x-rmsend-timestamp"), t);
        headers.insert(tokio_tungstenite::tungstenite::http::header::HeaderName::from_static("x-rmsend-signature"), s);
    }

    let stream = tokio::select! {
        _ = cancel_token.inner.cancelled() => return,
        r = tokio_tungstenite::connect_async(request) => match r {
            Ok((st, _)) => st,
            Err(e) => {
                let _ = sink.add_error(anyhow::anyhow!("Control push connect failed: {e}"));
                return;
            }
        },
    };

    let (mut write, mut read) = stream.split();
    // Keepalive ping loop.
    let cancel_for_ping = cancel_token.inner.clone();
    let (ping_stop_tx, mut ping_stop_rx) = tokio::sync::mpsc::channel::<()>(1);
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(std::time::Duration::from_secs(25));
        loop {
            tokio::select! {
                _ = ping_stop_rx.recv() => break,
                _ = cancel_for_ping.cancelled() => break,
                _ = interval.tick() => {
                    if write.send(WsTungMessage::Ping(tokio_tungstenite::tungstenite::Bytes::new())).await.is_err() {
                        break;
                    }
                }
            }
        }
    });

    loop {
        tokio::select! {
            _ = cancel_token.inner.cancelled() => break,
            next = read.next() => {
                let Some(Ok(msg)) = next else { break };
                match msg {
                    WsTungMessage::Text(text) => {
                        if let Some(converted) = parse_control_push_json(&text) {
                            if sink.add(converted).is_err() {
                                break;
                            }
                        }
                    }
                    WsTungMessage::Close(_) => break,
                    _ => {}
                }
            }
        }
    }
    drop(ping_stop_tx);
}

fn parse_control_push_json(text: &str) -> Option<WsServerMessage> {
    let value: serde_json::Value = serde_json::from_str(text).ok()?;
    let kind = value.get("type")?.as_str()?;
    let s = |k: &str| value.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
    match kind {
        "hello" => Some(WsServerMessage::ControlHello {
            server_id: s("serverId"),
            revision: value.get("revision").and_then(|v| v.as_i64()).unwrap_or(0),
        }),
        "config.changed" => Some(WsServerMessage::ConfigChanged {
            revision: value.get("revision").and_then(|v| v.as_i64()).unwrap_or(0),
        }),
        "device.request" => Some(WsServerMessage::DeviceRequest {
            request_id: s("requestId"),
            device_id: s("deviceId"),
            name: s("name"),
            platform: s("platform"),
            code: s("code"),
            expires_at: value.get("expiresAt").and_then(|v| v.as_i64()).unwrap_or(0),
        }),
        "device.changed" => Some(WsServerMessage::DeviceChanged {
            device_id: s("deviceId"),
            status: s("status"),
            role: value.get("role").and_then(|v| v.as_str()).map(str::to_string),
        }),
        "device.revoked" => Some(WsServerMessage::DeviceRevoked {
            device_id: s("deviceId"),
        }),
        _ => None,
    }
}

/// Connects to a zero-server public MQTT-over-WSS signaling channel.
/// Every room frame is end-to-end encrypted with ChaCha20-Poly1305 before publishing.
pub async fn connect_mqtt_channel(
    sink: StreamSink<WsServerMessage>,
    broker_urls: Vec<String>,
    info: ProposingClientInfo,
    private_key: String,
    channel_id: String,
    password: String,
    cancel_token: &crate::api::cancel::RsCancellationToken,
    on_connection: impl Fn(LsSignalingConnection) -> DartFnFuture<()>,
) {
    let signing_key = match localsend::crypto::token::parse_private_key(&private_key) {
        Ok(key) => key,
        Err(err) => {
            let _ = sink.add_error(anyhow::anyhow!(
                "Invalid private key (len={}): {err}",
                private_key.len()
            ));
            return;
        }
    };

    let Ok(client_info) = info.sign(&signing_key) else {
        let _ = sink.add_error(anyhow::anyhow!("Invalid client info"));
        return;
    };

    let connection = tokio::select! {
        _ = cancel_token.inner.cancelled() => {
            return;
        }
        result = localsend::webrtc::mqtt_signaling::connect_mqtt_signaling(
            &broker_urls,
            &client_info,
            &channel_id,
            &password,
        ) => {
            match result {
                Ok(connection) => connection,
                Err(e) => {
                    let _ = sink.add_error(e.to_string());
                    return;
                }
            }
        }
    };

    let (managed_connection, mut rx) = connection.start_listener();
    on_connection(LsSignalingConnection {
        inner: Arc::new(managed_connection),
    })
    .await;

    loop {
        tokio::select! {
            _ = cancel_token.inner.cancelled() => {
                break;
            }
            message = rx.recv() => {
                let Some(message) = message else {
                    break;
                };
                if sink.add(message).is_err() {
                    break;
                }
            }
        }
    }
}

pub struct LsSignalingConnection {
    inner: Arc<ManagedSignalingConnection>,
}

impl LsSignalingConnection {
    pub async fn update_info(&self, info: ClientInfoWithoutId) -> anyhow::Result<()> {
        self.inner.send_update(info).await?;
        Ok(())
    }

    pub async fn send_relay_text(
        &self,
        message: WsClientRelayTextMessage,
    ) -> anyhow::Result<()> {
        self.inner.send_relay_text(message).await?;
        Ok(())
    }

    pub async fn send_offer(
        &self,
        ice_servers: Vec<IceServerConfig>,
        target: Uuid,
        private_key: &str,
        expecting_public_key: Option<ExpectingPublicKey>,
        pin: Option<PinConfig>,
        files: Vec<FileDto>,
    ) -> anyhow::Result<RTCSendController> {
        let (status_tx, status_rx) = mpsc::channel::<RTCStatus>(8);
        let (selected_tx, selected_rx) = oneshot::channel::<HashSet<String>>();
        let (error_tx, error_rx) = mpsc::channel::<RTCFileError>(1);
        let (pin_tx, mut pin_rx) = mpsc::channel::<oneshot::Sender<String>>(1);
        let (pair_tx, pair_rx) = oneshot::channel::<oneshot::Sender<bool>>();
        let (send_tx, send_rx) = mpsc::channel::<RTCFile>(1);
        let connection_route = Arc::new(Mutex::new(None));
        let route_slot = Arc::clone(&connection_route);

        let managed_connection = self.inner.clone();

        let signing_key = localsend::crypto::token::parse_private_key(private_key)?;
        let expecting_public_key = match expecting_public_key {
            Some(key) => Some(localsend::crypto::token::parse_public_key(
                &key.public_key,
                &key.kind,
            )?),
            None => None,
        };

        tokio::spawn(async move {
            let result = localsend::webrtc::webrtc::send_offer(
                &managed_connection,
                ice_servers,
                target,
                signing_key,
                expecting_public_key,
                pin,
                files,
                status_tx.clone(),
                selected_tx,
                error_tx,
                pin_tx,
                pair_tx,
                send_rx,
                Some(route_slot),
            )
            .await;

            if let Err(e) = result {
                let _ = status_tx.send(RTCStatus::Error(e.to_string())).await;
            }
        });

        tokio::spawn(async move {
            // TODO: support pairing
            let Ok(pair_tx) = pair_rx.await else {
                return;
            };

            let _ = pair_tx.send(false);
        });

        let pin_sender = Arc::new(Mutex::new(None));

        tokio::spawn({
            let pin_sender = Arc::clone(&pin_sender);
            async move {
                while let Some(pin_tx) = pin_rx.recv().await {
                    *pin_sender.lock().await = Some(pin_tx);
                }
            }
        });

        Ok(RTCSendController {
            status_rx: Arc::new(Mutex::new(Some(status_rx))),
            selected_rx: Arc::new(Mutex::new(Some(selected_rx))),
            error_rx: Arc::new(Mutex::new(Some(error_rx))),
            pin_tx: pin_sender,
            send_tx: Arc::new(Mutex::new(Some(send_tx))),
            connection_route,
        })
    }

    pub async fn accept_offer(
        &self,
        ice_servers: Vec<IceServerConfig>,
        offer: WsServerSdpMessage,
        private_key: &str,
        expecting_public_key: Option<ExpectingPublicKey>,
        pin: Option<PinConfig>,
    ) -> anyhow::Result<RTCReceiveController> {
        let (status_tx, status_rx) = mpsc::channel::<RTCStatus>(8);
        let (files_tx, files_rx) = oneshot::channel::<Vec<FileDto>>();
        let (selected_tx, selected_rx) = oneshot::channel::<Option<HashSet<String>>>();
        let (error_tx, error_rx) = mpsc::channel::<RTCFileError>(1);
        let (receiving_tx, receiving_rx) = mpsc::channel::<RTCFile>(1);
        let (pin_tx, mut pin_rx) = mpsc::channel::<oneshot::Sender<String>>(1);
        let (file_status_tx, file_status_rx) = mpsc::channel::<RTCSendFileResponse>(1);

        let managed_connection = self.inner.clone();

        let signing_key = localsend::crypto::token::parse_private_key(private_key)?;
        let expecting_public_key = match expecting_public_key {
            Some(key) => Some(localsend::crypto::token::parse_public_key(
                &key.public_key,
                &key.kind,
            )?),
            None => None,
        };

        tokio::spawn(async move {
            let result = localsend::webrtc::webrtc::accept_offer(
                &managed_connection,
                ice_servers,
                &offer,
                signing_key,
                expecting_public_key,
                pin,
                status_tx.clone(),
                files_tx,
                selected_rx,
                error_tx,
                pin_tx,
                receiving_tx,
                file_status_rx,
            )
            .await;

            if let Err(e) = result {
                let _ = status_tx.send(RTCStatus::Error(e.to_string())).await;
            }
        });

        let pin_sender = Arc::new(Mutex::new(None));

        tokio::spawn({
            let pin_sender = Arc::clone(&pin_sender);
            async move {
                while let Some(pin_tx) = pin_rx.recv().await {
                    *pin_sender.lock().await = Some(pin_tx);
                }
            }
        });

        Ok(RTCReceiveController {
            status_rx: Arc::new(Mutex::new(Some(status_rx))),
            files_rx: Arc::new(Mutex::new(Some(files_rx))),
            selected_tx: Arc::new(Mutex::new(Some(selected_tx))),
            error_rx: Arc::new(Mutex::new(Some(error_rx))),
            pin_tx: pin_sender,
            receiving_rx: Arc::new(Mutex::new(Some(receiving_rx))),
            file_status_tx,
        })
    }
}

pub struct ExpectingPublicKey {
    pub public_key: String,

    /// "ed25519" or "rsa-pss"
    pub kind: String,
}

pub struct RTCSendController {
    status_rx: Arc<Mutex<Option<mpsc::Receiver<RTCStatus>>>>,
    selected_rx: Arc<Mutex<Option<oneshot::Receiver<HashSet<String>>>>>,
    error_rx: Arc<Mutex<Option<mpsc::Receiver<RTCFileError>>>>,
    pin_tx: Arc<Mutex<Option<oneshot::Sender<String>>>>,
    send_tx: Arc<Mutex<Option<mpsc::Sender<RTCFile>>>>,
    connection_route: Arc<Mutex<Option<String>>>,
}

impl RTCSendController {
    pub async fn listen_status(&self, sink: StreamSink<RTCStatus>) {
        let Some(mut status_rx) = self.status_rx.lock().await.take() else {
            let _ = sink.add_error(anyhow::anyhow!("Status stream already listened to"));
            return;
        };
        while let Some(status) = status_rx.recv().await {
            let _ = sink.add(status);
        }
    }

    pub async fn listen_selected_files(&self) -> anyhow::Result<HashSet<String>> {
        let Some(selected_rx) = self.selected_rx.lock().await.take() else {
            return Err(anyhow::anyhow!("Selected files already received"));
        };

        let Ok(selected) = selected_rx.await else {
            return Err(anyhow::anyhow!("Selected files channel closed"));
        };

        Ok(selected)
    }

    pub async fn listen_error(&self, sink: StreamSink<RTCFileError>) {
        let Some(mut error_rx) = self.error_rx.lock().await.take() else {
            let _ = sink.add_error(anyhow::anyhow!("Error stream already listened to"));
            return;
        };
        while let Some(error) = error_rx.recv().await {
            let _ = sink.add(error);
        }
    }

    pub async fn send_pin(&self, pin: String) -> anyhow::Result<()> {
        let Some(pin_tx) = self.pin_tx.lock().await.take() else {
            return Err(anyhow::anyhow!("Pin already sent"));
        };

        pin_tx
            .send(pin)
            .map_err(|_| anyhow::anyhow!("Pin channel closed"))?;

        Ok(())
    }

    pub async fn send_file(&self, file_id: String) -> anyhow::Result<RTCFileSender> {
        let send_tx = self
            .send_tx
            .lock()
            .await
            .clone()
            .ok_or_else(|| anyhow::anyhow!("Send session already finished"))?;
        let (tx, rx) = mpsc::channel::<Bytes>(16);
        send_tx
            .send(RTCFile {
                file_id,
                binary_rx: rx,
            })
            .await?;

        Ok(RTCFileSender { binary_tx: tx })
    }

    /// Explicitly signals that no more files will be sent so Rust flushes
    /// and transmits the end-of-session delimiter immediately instead of
    /// waiting for Dart GC to drop the controller.
    pub async fn finish(&self) {
        self.send_tx.lock().await.take();
    }

    /// Returns the detected active connection route ("P2P 直连" or "TURN 中继")
    /// once the WebRTC data channel has connected.
    pub async fn get_connection_route(&self) -> Option<String> {
        self.connection_route.lock().await.clone()
    }
}

pub struct RTCFileSender {
    binary_tx: mpsc::Sender<Bytes>,
}

impl RTCFileSender {
    pub async fn send(&self, data: Vec<u8>) -> anyhow::Result<()> {
        self.binary_tx.send(Bytes::from(data)).await?;
        Ok(())
    }
}

pub struct RTCReceiveController {
    status_rx: Arc<Mutex<Option<mpsc::Receiver<RTCStatus>>>>,
    files_rx: Arc<Mutex<Option<oneshot::Receiver<Vec<FileDto>>>>>,
    selected_tx: Arc<Mutex<Option<oneshot::Sender<Option<HashSet<String>>>>>>,
    error_rx: Arc<Mutex<Option<mpsc::Receiver<RTCFileError>>>>,
    pin_tx: Arc<Mutex<Option<oneshot::Sender<String>>>>,
    receiving_rx: Arc<Mutex<Option<mpsc::Receiver<RTCFile>>>>,
    file_status_tx: mpsc::Sender<RTCSendFileResponse>,
}

impl RTCReceiveController {
    pub async fn listen_status(&self, sink: StreamSink<RTCStatus>) {
        let Some(mut status_rx) = self.status_rx.lock().await.take() else {
            let _ = sink.add_error(anyhow::anyhow!("Status stream already listened to"));
            return;
        };
        while let Some(status) = status_rx.recv().await {
            let _ = sink.add(status);
        }
    }

    pub async fn listen_files(&self) -> anyhow::Result<Vec<FileDto>> {
        let Some(files_rx) = self.files_rx.lock().await.take() else {
            return Err(anyhow::anyhow!("Files already received"));
        };

        let Ok(files) = files_rx.await else {
            return Err(anyhow::anyhow!("Files channel closed"));
        };

        Ok(files)
    }

    pub async fn send_pin(&self, pin: String) -> anyhow::Result<()> {
        let Some(pin_tx) = self.pin_tx.lock().await.take() else {
            return Err(anyhow::anyhow!("Pin already sent"));
        };

        pin_tx
            .send(pin)
            .map_err(|_| anyhow::anyhow!("Pin channel closed"))?;

        Ok(())
    }

    pub async fn send_selection(&self, selection: HashSet<String>) -> anyhow::Result<()> {
        let Some(selected_tx) = self.selected_tx.lock().await.take() else {
            return Err(anyhow::anyhow!("Selected files already sent"));
        };

        selected_tx
            .send(Some(selection))
            .map_err(|_| anyhow::anyhow!("Selected files channel closed"))?;

        Ok(())
    }

    pub async fn decline(&self) -> anyhow::Result<()> {
        let Some(selected_tx) = self.selected_tx.lock().await.take() else {
            return Err(anyhow::anyhow!("Selected files already sent"));
        };

        selected_tx
            .send(None)
            .map_err(|_| anyhow::anyhow!("Selected files channel closed"))?;

        Ok(())
    }

    pub async fn listen_error(&self, sink: StreamSink<RTCFileError>) {
        let Some(mut error_rx) = self.error_rx.lock().await.take() else {
            let _ = sink.add_error(anyhow::anyhow!("Error stream already listened to"));
            return;
        };
        while let Some(error) = error_rx.recv().await {
            let _ = sink.add(error);
        }
    }

    pub async fn listen_receiving(&self, sink: StreamSink<RTCFileReceiver>) {
        let Some(mut receiving_rx) = self.receiving_rx.lock().await.take() else {
            let _ = sink.add_error(anyhow::anyhow!("Receiving stream already listened to"));
            return;
        };
        while let Some(file) = receiving_rx.recv().await {
            let _ = sink.add(RTCFileReceiver {
                file_id: file.file_id,
                binary_rx: Arc::new(Mutex::new(Some(file.binary_rx))),
            });
        }
    }

    pub async fn send_file_status(&self, status: RTCSendFileResponse) -> anyhow::Result<()> {
        self.file_status_tx.send(status).await?;
        Ok(())
    }
}

pub struct RTCFileReceiver {
    file_id: String,
    binary_rx: Arc<Mutex<Option<mpsc::Receiver<Bytes>>>>,
}

impl RTCFileReceiver {
    pub fn get_file_id(&self) -> String {
        self.file_id.to_owned()
    }

    pub async fn receive(&self, sink: StreamSink<Vec<u8>>) -> anyhow::Result<()> {
        let Some(rx) = self.binary_rx.lock().await.take() else {
            return Err(anyhow::anyhow!("File receiver listened to"));
        };

        let mut rx = crate::util::bytes::buffer_receiver(rx).await;

        while let Some(data) = rx.recv().await {
            let _ = sink.add(data);
        }

        Ok(())
    }
}

/// Owns a writable file descriptor while received chunks are written to it.
///
/// Android SAF hands out a raw descriptor from `createFile`. The descriptor is
/// consumed by [create_file_writer]; dropping the writer closes it.
pub struct RTCFileWriter {
    file: Arc<Mutex<Option<tokio::fs::File>>>,
}

/// Wraps an owned writable file descriptor (for example an Android SAF document)
/// so received chunks can be written without buffering the whole file in Dart.
pub fn create_file_writer(file_descriptor: i32) -> anyhow::Result<RTCFileWriter> {
    #[cfg(unix)]
    {
        use std::os::fd::FromRawFd;

        // SAFETY: the caller transfers ownership of the descriptor returned by
        // Android's createFile to the writer. File closes it when dropped.
        let std_file = unsafe { std::fs::File::from_raw_fd(file_descriptor) };
        Ok(RTCFileWriter {
            file: Arc::new(Mutex::new(Some(tokio::fs::File::from_std(std_file)))),
        })
    }
    #[cfg(not(unix))]
    {
        let _ = file_descriptor;
        anyhow::bail!("File descriptors are only supported on Unix platforms")
    }
}

impl RTCFileWriter {
    pub async fn write(&self, data: Vec<u8>) -> anyhow::Result<()> {
        let mut guard = self.file.lock().await;
        let Some(file) = guard.as_mut() else {
            anyhow::bail!("File writer is closed");
        };
        if !data.is_empty() {
            file.write_all(&data).await?;
        }
        Ok(())
    }

    pub async fn finish(&self) -> anyhow::Result<()> {
        let Some(mut file) = self.file.lock().await.take() else {
            anyhow::bail!("File writer is closed");
        };
        file.flush().await?;
        file.shutdown().await?;
        Ok(())
    }

    pub async fn abort(&self) {
        // Dropping the File closes the descriptor, but deliberately leaves the
        // partial document for the caller to delete through its provider.
        let _ = self.file.lock().await.take();
    }
}

#[frb(mirror(PinConfig))]
pub struct _PinConfig {
    pub pin: String,
    pub max_tries: u8,
}

#[frb(mirror(WsServerMessage))]
pub enum _WsServerMessage {
    Hello {
        client: ClientInfo,
        peers: Vec<ClientInfo>,
    },
    Join {
        peer: ClientInfo,
    },
    Update {
        peer: ClientInfo,
    },
    Left {
        peer_id: Uuid,
    },
    Offer(WsServerSdpMessage),
    Answer(WsServerSdpMessage),
    Candidate(WsServerIceCandidateMessage),
    RelayText(WsServerRelayTextMessage),
    Error {
        code: u16,
    },
    ConfigChanged {
        revision: i64,
    },
    DeviceRequest {
        request_id: String,
        device_id: String,
        name: String,
        platform: String,
        code: String,
        expires_at: i64,
    },
    DeviceChanged {
        device_id: String,
        status: String,
        role: Option<String>,
    },
    DeviceRevoked {
        device_id: String,
    },
    ControlHello {
        server_id: String,
        revision: i64,
    },
}

#[frb(mirror(ChannelMessageKind))]
pub enum _ChannelMessageKind {
    Text,
    Clipboard,
    FileFallback,
}

#[frb(mirror(WsServerRelayTextMessage))]
pub struct _WsServerRelayTextMessage {
    pub message_id: Uuid,
    pub sender: ClientInfo,
    pub kind: ChannelMessageKind,
    pub encrypted: bool,
    pub nonce: String,
    pub payload: String,
    pub created_at: u64,
    pub offline: bool,
}

#[frb(mirror(WsClientRelayTextMessage))]
pub struct _WsClientRelayTextMessage {
    pub message_id: Uuid,
    pub target: Option<Uuid>,
    pub target_token: Option<String>,
    pub kind: ChannelMessageKind,
    pub encrypted: bool,
    pub nonce: String,
    pub payload: String,
    pub created_at: u64,
    pub store_offline: bool,
}

#[frb(mirror(ChannelAuth))]
pub struct _ChannelAuth {
    pub channel_id: String,
    pub auth_token: Option<String>,
    pub server_token: Option<String>,
}

#[frb(mirror(IceServerConfig))]
pub struct _IceServerConfig {
    pub urls: Vec<String>,
    pub username: Option<String>,
    pub credential: Option<String>,
}

#[frb(mirror(ClientInfo))]
pub struct _ClientInfo {
    pub id: Uuid,
    pub alias: String,
    pub version: String,
    pub device_model: Option<String>,
    pub device_type: Option<DeviceType>,
    pub token: String,
}

#[frb(mirror(ClientInfoWithoutId))]
pub struct _ClientInfoWithoutId {
    pub alias: String,
    pub version: String,
    pub device_model: Option<String>,
    pub device_type: Option<DeviceType>,
    pub token: String,
}

#[frb(mirror(WsServerSdpMessage))]
pub struct _WsServerSdpMessage {
    pub peer: ClientInfo,
    pub session_id: String,
    pub sdp: String,
}

#[frb(mirror(WsServerIceCandidateMessage))]
pub struct _WsServerIceCandidateMessage {
    pub peer_id: Uuid,
    pub session_id: String,
    pub candidate: String,
    pub sdp_mid: Option<String>,
    pub sdp_mline_index: Option<u16>,
}

#[frb(mirror(RTCStatus))]
pub enum _RTCStatus {
    SdpExchanged,
    Connected,
    PinRequired,
    TooManyAttempts,
    Declined,
    Sending,
    Finished,
    Error(String),
}

#[frb(mirror(RTCFileError))]
pub struct _RTCFileError {
    pub file_id: String,
    pub error: String,
}

#[frb(mirror(RTCSendFileResponse))]
pub struct _RTCSendFileResponse {
    pub id: String,
    pub success: bool,
    pub error: Option<String>,
}
