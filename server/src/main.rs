use crate::controller::{relay_controller, ws_controller};
use crate::control::store::{ControlOptions, ControlPlane};
use axum::extract::DefaultBodyLimit;
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::Router;
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;

mod config;
mod control;
mod controller;
mod util;

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() > 1 {
        run_cli(&args[1..]).await;
        return;
    }

    let app_state = config::init::init().await;
    let app = configure_routes(app_state).into_make_service_with_connect_info::<SocketAddr>();

    let server_ip = std::env::var("SERVER_IP").unwrap_or_else(|_| "0.0.0.0".to_string());
    let server_port = std::env::var("SERVER_PORT").unwrap_or_else(|_| "3000".to_string());
    let bind_address = format!("{server_ip}:{server_port}");

    let listener = tokio::net::TcpListener::bind(bind_address.clone())
        .await
        .unwrap();
    tracing::info!("Listening on http://{bind_address}");
    axum::serve(listener, app).await.unwrap();
}

/// Local operator subcommands (never exposed over HTTP):
///   rmsend-server reclaim [data-dir]
///   rmsend-server list-devices [data-dir]
///   rmsend-server set-entry-url <url> [data-dir]
///   rmsend-server backup [data-dir]
async fn run_cli(args: &[String]) {
    let cmd = args[0].as_str();
    let data_dir_arg = match cmd {
        "set-entry-url" if args.len() >= 3 => args.get(3).map(String::as_str),
        _ => args.get(1).map(String::as_str),
    };
    let data_dir = data_dir_arg
        .map(std::path::PathBuf::from)
        .unwrap_or_else(control::store::data_dir_from_env);
    let master_key = match control::store::load_or_create_master_key(&data_dir) {
        Ok(k) => k,
        Err(e) => {
            eprintln!("master key error: {e}");
            std::process::exit(1);
        }
    };
    let cp = match ControlPlane::open(&data_dir, master_key, ControlOptions::default()) {
        Ok(cp) => cp,
        Err(e) => {
            eprintln!("open control.db error: {e}");
            std::process::exit(1);
        }
    };
    match cmd {
        "reclaim" | "reopen-claim" => match cp.reopen_claim("cli") {
            Ok(code) => {
                // Operator terminal only: print a fresh one-time claim code + import payload.
                println!("claim reopened; previous active devices revoked");
                println!("claimCode={code}");
            }
            Err(e) => {
                eprintln!("reclaim failed: {e}");
                std::process::exit(1);
            }
        },
        "list-devices" => {
            match cp.list_devices() {
                Ok(v) => {
                    if let Some(list) = v["devices"].as_array() {
                        for d in list {
                            println!("{}\t{}\t{}\t{}\t{}", d["deviceId"].as_str().unwrap_or(""), d["name"].as_str().unwrap_or(""), d["platform"].as_str().unwrap_or(""), d["role"].as_str().unwrap_or(""), d["status"].as_str().unwrap_or(""));
                        }
                    }
                }
                Err(e) => {
                    eprintln!("list-devices failed: {}", e.message);
                    std::process::exit(1);
                }
            }
        }
        "set-entry-url" => {
            let Some(url) = args.get(1) else {
                eprintln!("usage: rmsend-server set-entry-url <https://url> [data-dir]");
                std::process::exit(2);
            };
            match cp.set_entry_url_local(url, "cli") {
                Ok(rev) => println!("active_entry_url updated, revision={rev}"),
                Err(e) => {
                    eprintln!("set-entry-url failed: {e}");
                    std::process::exit(1);
                }
            }
        }
        "backup" => {
            let db_path = data_dir.join("control.db");
            match control::store::backup_database(&data_dir, &db_path, 7) {
                Ok(p) => println!("{}", p.display()),
                Err(e) => {
                    eprintln!("backup failed: {e}");
                    std::process::exit(1);
                }
            }
        }
        _ => {
            eprintln!("unknown subcommand '{cmd}'. expected: reclaim | reopen-claim | list-devices | set-entry-url | backup");
            std::process::exit(2);
        }
    }
}

pub fn configure_routes(app_state: config::state::AppState) -> Router {
    let relay_route = || {
        post(relay_controller::relay_upload)
            .layer(DefaultBodyLimit::disable())
            .get(relay_controller::relay_download)
    };
    let control_enabled = app_state.control_plane().is_some();
    let base = Router::new()
        .route("/health", get(health_handler))
        .route("/rmsend/health", get(health_handler))
        .route("/v1/ws", get(ws_controller::ws_handler))
        .route("/rmsend/v1/ws", get(ws_controller::ws_handler))
        .route("/v1/relay/{transfer_id}", relay_route())
        .route("/rmsend/v1/relay/{transfer_id}", relay_route());
    let base = if control_enabled {
        base.merge(crate::control::handlers::control_routes())
            .route("/rmsend/v1/owner-sub/ws", get(owner_sub_ws_handler))
    } else {
        base
    };
    base.with_state(app_state)
}

#[allow(dead_code)]
pub fn open_control_plane_for_test(data_dir: &Path, master_hex: &str) -> Arc<ControlPlane> {
    let key = control::store::parse_master_key_hex(master_hex).unwrap();
    let mut opts = ControlOptions::default();
    opts.backup_on_open = false;
    Arc::new(ControlPlane::open(data_dir, key, opts).unwrap())
}

async fn health_handler() -> (StatusCode, &'static str) {
    (StatusCode::OK, "ok")
}

/// Dedicated control-plane push WebSocket: pure JSON control notifications
/// (`{"type":"config.changed","revision":...}` etc.) without a channel room.
/// Authenticated with X-Rmsend-Device / Timestamp / Signature for path `/rmsend/v1/owner-sub/ws`.
async fn owner_sub_ws_handler(
    axum::extract::State(state): axum::extract::State<config::state::AppState>,
    ws: axum::extract::ws::WebSocketUpgrade,
    headers: axum::http::HeaderMap,
) -> axum::response::Response {
    let Some(cp) = state.control_plane().cloned() else {
        return StatusCode::NOT_FOUND.into_response();
    };
    let Some(device_id) = headers.get("x-rmsend-device").and_then(|v| v.to_str().ok()).map(str::trim).map(str::to_string) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let Some(device) = cp.find_device(&device_id) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    if device.status != "active" || device.role != "owner" {
        return StatusCode::FORBIDDEN.into_response();
    }
    if !control::auth::verify_headers_for_device(&device.public_key, &axum::http::Method::GET, "/rmsend/v1/owner-sub/ws", b"", &headers) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    ws.on_upgrade(move |socket| run_owner_sub_socket(cp, device_id, socket))
}

async fn run_owner_sub_socket(cp: std::sync::Arc<ControlPlane>, device_id: String, socket: axum::extract::ws::WebSocket) {
    use axum::extract::ws::Message;
    use futures_util::{SinkExt, StreamExt};
    let (mut sender, mut receiver) = socket.split();
    let (tx, mut rx) = tokio::sync::mpsc::channel::<String>(64);
    let sub_id = cp.register_subscriber(&device_id, tx);
    let hello = serde_json::json!({"type": "hello", "serverId": cp.server_id(), "revision": cp.current_revision()}).to_string();
    if sender.send(Message::Text(hello.into())).await.is_err() {
        cp.unregister_subscriber(&device_id, sub_id);
        return;
    }
    let mut check = tokio::time::interval(std::time::Duration::from_secs(30));
    check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            _ = check.tick() => {
                let alive = cp.find_device(&device_id).map(|d| d.status == "active" && d.role == "owner").unwrap_or(false);
                if !alive {
                    let _ = sender.send(Message::Text(serde_json::json!({"type": "device.revoked", "deviceId": device_id}).to_string().into())).await;
                    let _ = sender.close().await;
                    break;
                }
            }
            outgoing = rx.recv() => {
                match outgoing {
                    Some(text) => {
                        let is_self_revoked = text.contains("\"device.revoked\"") && text.contains(&device_id);
                        if sender.send(Message::Text(text.into())).await.is_err() {
                            break;
                        }
                        if is_self_revoked {
                            let _ = sender.close().await;
                            break;
                        }
                    }
                    None => break,
                }
            }
            incoming = receiver.next() => {
                match incoming {
                    Some(Ok(Message::Ping(data))) => {
                        if sender.send(Message::Pong(data)).await.is_err() { break; }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    _ => {}
                }
            }
        }
    }
    cp.unregister_subscriber(&device_id, sub_id);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::state::{AppState, ServerConfig};
    use crate::util::proxy::TrustedProxies;
    use localsend::crypto::channel::{decrypt_channel_text, derive_channel_keys, encrypt_channel_text};
    use localsend::model::discovery::DeviceType;
    use localsend::webrtc::signaling::{
        ChannelAuth, ChannelMessageKind, ClientInfoWithoutId, SignalingConnection,
        WsClientRelayTextMessage, WsServerMessage,
    };
    use std::time::Duration;
    use tokio::time::timeout;
    use uuid::Uuid;

    async fn spawn_server(config: ServerConfig) -> SocketAddr {
        let state = AppState::new(TrustedProxies::parse("").unwrap(), config);
        let app = configure_routes(state).into_make_service_with_connect_info::<SocketAddr>();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        addr
    }

    fn peer_info(alias: &str, token: &str) -> ClientInfoWithoutId {
        ClientInfoWithoutId {
            alias: alias.to_string(),
            version: "2.3".to_string(),
            device_model: Some("Test".to_string()),
            device_type: Some(DeviceType::Desktop),
            token: token.to_string(),
        }
    }

    #[tokio::test]
    async fn health_endpoint_returns_ok() {
        let addr = spawn_server(ServerConfig::default()).await;
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        stream
            .write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        stream.read_to_string(&mut resp).await.unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 OK"), "unexpected response: {resp}");
        assert!(resp.ends_with("ok"));
    }

    #[tokio::test]
    async fn legacy_ip_room_still_works() {
        let addr = spawn_server(ServerConfig::default()).await;
        let uri = format!("ws://{addr}/v1/ws");

        let mut a = SignalingConnection::connect(&uri, &peer_info("A", "tok-a"))
            .await
            .unwrap();
        let b = SignalingConnection::connect(&uri, &peer_info("B", "tok-b"))
            .await
            .unwrap();

        assert_ne!(a.client.id, b.client.id);
        let msg = timeout(Duration::from_secs(2), async {
            loop {
                if let Some(m) = a.rx.recv().await {
                    if let WsServerMessage::Join { peer } = m {
                        break peer;
                    }
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(msg.alias, "B");
    }

    #[tokio::test]
    async fn channel_isolation_and_password_auth() {
        let addr = spawn_server(ServerConfig::default()).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys_ok = derive_channel_keys("private-1", "correct-pw");
        let keys_bad = derive_channel_keys("private-1", "wrong-pw");
        let keys_other = derive_channel_keys("friend-2", "other-pw");

        let ch_ok = ChannelAuth {
            channel_id: "private-1".to_string(),
            auth_token: Some(keys_ok.auth_token.clone()),
            server_token: None,
        };
        let ch_bad = ChannelAuth {
            channel_id: "private-1".to_string(),
            auth_token: Some(keys_bad.auth_token.clone()),
            server_token: None,
        };
        let ch_other = ChannelAuth {
            channel_id: "friend-2".to_string(),
            auth_token: Some(keys_other.auth_token.clone()),
            server_token: None,
        };

        let mut a = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("PC", "tok-pc"),
            Some(&ch_ok),
        )
        .await
        .unwrap();

        // Wrong password rejected with 401
        let err = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Intruder", "tok-x"),
            Some(&ch_bad),
        )
        .await;
        assert!(err.is_err());
        assert!(
            err.err().unwrap().to_string().contains("401"),
            "expected HTTP 401 for wrong password"
        );

        // Other channel is isolated
        let mut c = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Friend", "tok-f"),
            Some(&ch_other),
        )
        .await
        .unwrap();
        let hello_c = timeout(Duration::from_secs(2), c.rx.recv())
            .await
            .unwrap()
            .unwrap();
        match hello_c {
            WsServerMessage::Hello { peers, .. } => assert!(peers.is_empty()),
            other => panic!("expected Hello, got {other:?}"),
        }

        // Second device with correct password joins and sees PC
        let mut b = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Phone", "tok-phone"),
            Some(&ch_ok),
        )
        .await
        .unwrap();
        let hello_b = timeout(Duration::from_secs(2), b.rx.recv())
            .await
            .unwrap()
            .unwrap();
        match hello_b {
            WsServerMessage::Hello { peers, .. } => {
                assert_eq!(peers.len(), 1);
                assert_eq!(peers[0].alias, "PC");
            }
            other => panic!("expected Hello, got {other:?}"),
        }

        // PC receives Join for Phone
        let join_a = timeout(Duration::from_secs(2), async {
            loop {
                match a.rx.recv().await.unwrap() {
                    WsServerMessage::Join { peer } => break peer,
                    _ => continue,
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(join_a.alias, "Phone");
    }

    #[tokio::test]
    async fn server_access_token_enforced() {
        let mut config = ServerConfig::default();
        config.server_access_token = Some("top-secret-server-key".to_string());
        let addr = spawn_server(config).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys = derive_channel_keys("my-ch", "pw");
        let missing = ChannelAuth {
            channel_id: "my-ch".to_string(),
            auth_token: Some(keys.auth_token.clone()),
            server_token: None,
        };
        let wrong = ChannelAuth {
            channel_id: "my-ch".to_string(),
            auth_token: Some(keys.auth_token.clone()),
            server_token: Some("wrong-key".to_string()),
        };
        let valid = ChannelAuth {
            channel_id: "my-ch".to_string(),
            auth_token: Some(keys.auth_token),
            server_token: Some("top-secret-server-key".to_string()),
        };

        let e1 = SignalingConnection::connect_with_channel(&uri, &peer_info("A", "tok-a"), Some(&missing))
            .await
            .err()
            .unwrap();
        assert!(e1.to_string().contains("403"), "expected 403, got {e1}");

        let e2 = SignalingConnection::connect_with_channel(&uri, &peer_info("A", "tok-a"), Some(&wrong))
            .await
            .err()
            .unwrap();
        assert!(e2.to_string().contains("403"), "expected 403, got {e2}");

        assert!(
            SignalingConnection::connect_with_channel(&uri, &peer_info("A", "tok-a"), Some(&valid))
                .await
                .is_ok()
        );
    }

    #[tokio::test]
    async fn live_relay_text_with_e2e_crypto() {
        let addr = spawn_server(ServerConfig::default()).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys = derive_channel_keys("home", "pass123");
        let ch = ChannelAuth {
            channel_id: "home".to_string(),
            auth_token: Some(keys.auth_token.clone()),
            server_token: None,
        };

        let a = SignalingConnection::connect_with_channel(&uri, &peer_info("PC", "tok-pc"), Some(&ch))
            .await
            .unwrap();
        let mut b = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Phone", "tok-phone"),
            Some(&ch),
        )
        .await
        .unwrap();

        let (nonce, ciphertext) =
            encrypt_channel_text(&keys.e2e_key, "home", "验证码：839201").unwrap();
        let msg_id = Uuid::new_v4();
        a.send_relay_text(WsClientRelayTextMessage {
            message_id: msg_id,
            target: Some(b.client.id),
            target_token: Some("tok-phone".to_string()),
            kind: ChannelMessageKind::Text,
            encrypted: true,
            nonce,
            payload: ciphertext,
            created_at: 1_700_000_000_000,
            store_offline: false,
        })
        .await
        .unwrap();

        let relayed = timeout(Duration::from_secs(2), async {
            loop {
                if let WsServerMessage::RelayText(msg) = b.rx.recv().await.unwrap() {
                    break msg;
                }
            }
        })
        .await
        .unwrap();

        assert_eq!(relayed.message_id, msg_id);
        assert!(!relayed.offline);
        assert_eq!(relayed.kind, ChannelMessageKind::Text);
        let plain =
            decrypt_channel_text(&keys.e2e_key, "home", &relayed.nonce, &relayed.payload).unwrap();
        assert_eq!(plain, "验证码：839201");
    }

    #[tokio::test]
    async fn offline_queue_replays_once_on_reconnect() {
        let addr = spawn_server(ServerConfig::default()).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys = derive_channel_keys("vault", "secret");
        let ch = ChannelAuth {
            channel_id: "vault".to_string(),
            auth_token: Some(keys.auth_token.clone()),
            server_token: None,
        };

        let sender = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("PC", "tok-pc"),
            Some(&ch),
        )
        .await
        .unwrap();

        let (n1, c1) = encrypt_channel_text(&keys.e2e_key, "vault", "targeted-offline").unwrap();
        sender
            .send_relay_text(WsClientRelayTextMessage {
                message_id: Uuid::new_v4(),
                target: Some(Uuid::new_v4()), // offline peer uuid
                target_token: Some("tok-phone".to_string()),
                kind: ChannelMessageKind::Text,
                encrypted: true,
                nonce: n1,
                payload: c1,
                created_at: 100,
                store_offline: true,
            })
            .await
            .unwrap();

        let (n2, c2) = encrypt_channel_text(&keys.e2e_key, "vault", "broadcast-offline").unwrap();
        sender
            .send_relay_text(WsClientRelayTextMessage {
                message_id: Uuid::new_v4(),
                target: None,
                target_token: None,
                kind: ChannelMessageKind::Clipboard,
                encrypted: true,
                nonce: n2,
                payload: c2,
                created_at: 200,
                store_offline: true,
            })
            .await
            .unwrap();

        // Wait briefly so the server processes both frames before phone joins.
        tokio::time::sleep(Duration::from_millis(50)).await;

        // First connect receives both queued messages with offline = true.
        let mut phone = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Phone", "tok-phone"),
            Some(&ch),
        )
        .await
        .unwrap();

        let mut received = Vec::new();
        while received.len() < 2 {
            match timeout(Duration::from_secs(2), phone.rx.recv())
                .await
                .unwrap()
                .unwrap()
            {
                WsServerMessage::RelayText(m) => {
                    assert!(m.offline);
                    received.push(
                        decrypt_channel_text(&keys.e2e_key, "vault", &m.nonce, &m.payload).unwrap(),
                    );
                }
                _ => continue,
            }
        }
        assert_eq!(received, vec!["targeted-offline", "broadcast-offline"]);
        drop(phone);

        // Reconnecting a second time must NOT replay already-delivered messages.
        let mut phone2 = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Phone", "tok-phone"),
            Some(&ch),
        )
        .await
        .unwrap();
        let next = timeout(Duration::from_millis(200), async {
            loop {
                match phone2.rx.recv().await {
                    Some(WsServerMessage::RelayText(m)) => break Some(m),
                    Some(_) => continue,
                    None => break None,
                }
            }
        })
        .await;
        assert!(next.is_err(), "expected no duplicate replay on second reconnect");
    }

    #[tokio::test]
    async fn oversized_relay_text_returns_413() {
        let mut config = ServerConfig::default();
        config.max_text_payload_bytes = 32;
        let addr = spawn_server(config).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys = derive_channel_keys("small", "pw");
        let ch = ChannelAuth {
            channel_id: "small".to_string(),
            auth_token: Some(keys.auth_token.clone()),
            server_token: None,
        };

        let mut client = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("PC", "tok-pc"),
            Some(&ch),
        )
        .await
        .unwrap();

        client
            .send_relay_text(WsClientRelayTextMessage {
                message_id: Uuid::new_v4(),
                target: None,
                target_token: None,
                kind: ChannelMessageKind::Text,
                encrypted: false,
                nonce: String::new(),
                payload: "x".repeat(64),
                created_at: 1,
                store_offline: false,
            })
            .await
            .unwrap();

        let err_code = timeout(Duration::from_secs(2), async {
            loop {
                match client.rx.recv().await.unwrap() {
                    WsServerMessage::Error { code } => break code,
                    _ => continue,
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(err_code, 413);
    }

    #[tokio::test]
    async fn offline_queue_replays_more_than_channel_capacity_without_deadlock() {
        let mut config = ServerConfig::default();
        config.max_offline_messages_per_channel = 140;
        let addr = spawn_server(config).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys = derive_channel_keys("bulk-replay", "pw");
        let ch = ChannelAuth {
            channel_id: "bulk-replay".to_string(),
            auth_token: Some(keys.auth_token.clone()),
            server_token: None,
        };

        let sender = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("PC", "tok-pc"),
            Some(&ch),
        )
        .await
        .unwrap();

        for i in 0..135 {
            let (nonce, payload) =
                encrypt_channel_text(&keys.e2e_key, "bulk-replay", &format!("msg-{i}")).unwrap();
            sender
                .send_relay_text(WsClientRelayTextMessage {
                    message_id: Uuid::new_v4(),
                    target: None,
                    target_token: None,
                    kind: ChannelMessageKind::Text,
                    encrypted: true,
                    nonce,
                    payload,
                    created_at: i as u64,
                    store_offline: true,
                })
                .await
                .unwrap();
        }

        tokio::time::sleep(Duration::from_millis(80)).await;

        let mut receiver = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Phone", "tok-phone"),
            Some(&ch),
        )
        .await
        .unwrap();

        let mut count = 0usize;
        timeout(Duration::from_secs(3), async {
            while count < 135 {
                if let Some(WsServerMessage::RelayText(m)) = receiver.rx.recv().await {
                    assert!(m.offline);
                    count += 1;
                }
            }
        })
        .await
        .expect("timed out replaying > PEER_CHANNEL_CAPACITY offline messages");
        assert_eq!(count, 135);
    }

    #[tokio::test]
    async fn client_falls_back_to_legacy_query_auth_on_old_server() {
        use axum::extract::{Query, WebSocketUpgrade};
        use axum::response::Response;
        use serde::Deserialize;

        #[derive(Deserialize)]
        struct LegacyQuery {
            #[serde(default)]
            a: Option<String>,
            #[serde(default)]
            k: Option<String>,
        }

        async fn legacy_ws(
            ws: WebSocketUpgrade,
            Query(q): Query<LegacyQuery>,
        ) -> Result<Response, StatusCode> {
            // Deliberately ignore X-Channel-Auth / Authorization headers to mimic an older server.
            if q.a.as_deref() != Some("legacy-auth-tok") || q.k.as_deref() != Some("legacy-srv-tok")
            {
                return Err(StatusCode::UNAUTHORIZED);
            }
            Ok(ws.on_upgrade(|mut socket| async move {
                use axum::extract::ws::Message;
                let hello = serde_json::to_string(&WsServerMessage::Hello {
                    client: localsend::webrtc::signaling::ClientInfo::from(
                        peer_info("PC", "tok-pc"),
                        Uuid::new_v4(),
                    ),
                    peers: Vec::new(),
                })
                .unwrap();
                let _ = socket.send(Message::Text(hello.into())).await;
            }))
        }

        let app = Router::new().route("/v1/ws", get(legacy_ws));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let ch = ChannelAuth {
            channel_id: "legacy-ch".to_string(),
            auth_token: Some("legacy-auth-tok".to_string()),
            server_token: Some("legacy-srv-tok".to_string()),
        };
        let uri = format!("ws://{addr}/v1/ws");
        let conn = SignalingConnection::connect_with_channel(&uri, &peer_info("PC", "tok-pc"), Some(&ch))
            .await
            .expect("expected client to transparently fall back to ?a=/?k= query auth");
        assert_eq!(conn.client.alias, "PC");
    }

    #[tokio::test]
    async fn scoped_channel_ticket_allows_matching_channel_and_blocks_others() {
        let mut config = ServerConfig::default();
        config.server_access_token = Some("master-secret-token".to_string());
        let addr = spawn_server(config).await;
        let uri = format!("ws://{addr}/v1/ws");

        let ticket_a = localsend::crypto::channel::derive_channel_ticket("master-secret-token", "room-a");

        // Ticket for room-a succeeds on room-a.
        let ok_a = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Guest", "tok-guest"),
            Some(&ChannelAuth {
                channel_id: "room-a".to_string(),
                auth_token: None,
                server_token: Some(ticket_a.clone()),
            }),
        )
        .await;
        assert!(ok_a.is_ok(), "scoped ticket should allow matching channel");

        // Same ticket fails on room-b.
        let err_b = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Guest", "tok-guest"),
            Some(&ChannelAuth {
                channel_id: "room-b".to_string(),
                auth_token: None,
                server_token: Some(ticket_a.clone()),
            }),
        )
        .await;
        assert!(err_b.is_err(), "scoped ticket must not allow a different channel");

        // Same ticket fails on legacy IP room (no channel ID).
        let err_legacy = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Guest", "tok-guest"),
            Some(&ChannelAuth {
                channel_id: String::new(),
                auth_token: None,
                server_token: Some(ticket_a),
            }),
        )
        .await;
        assert!(err_legacy.is_err(), "scoped ticket must not allow legacy IP room");

        // Full master token still works on room-b.
        let ok_master = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Owner", "tok-owner"),
            Some(&ChannelAuth {
                channel_id: "room-b".to_string(),
                auth_token: None,
                server_token: Some("master-secret-token".to_string()),
            }),
        )
        .await;
        assert!(ok_master.is_ok(), "master token should access any channel");
    }

    #[tokio::test]
    async fn trickle_ice_candidate_forwarded_to_target_peer() {
        use localsend::webrtc::signaling::WsClientIceCandidateMessage;

        let addr = spawn_server(ServerConfig::default()).await;
        let uri = format!("ws://{addr}/v1/ws");

        let keys = derive_channel_keys("ice-room", "pw");
        let ch = ChannelAuth {
            channel_id: "ice-room".to_string(),
            auth_token: Some(keys.auth_token),
            server_token: None,
        };

        let a = SignalingConnection::connect_with_channel(&uri, &peer_info("PC", "tok-pc"), Some(&ch))
            .await
            .unwrap();
        let mut b = SignalingConnection::connect_with_channel(
            &uri,
            &peer_info("Phone", "tok-phone"),
            Some(&ch),
        )
        .await
        .unwrap();

        let candidate_str = "candidate:1 1 UDP 2122260223 192.168.1.10 50000 typ host".to_string();
        a.send_candidate(WsClientIceCandidateMessage {
            session_id: "sess-ice-1".to_string(),
            target: b.client.id,
            candidate: candidate_str.clone(),
            sdp_mid: Some("0".to_string()),
            sdp_mline_index: Some(0),
        })
        .await
        .unwrap();

        let received = timeout(Duration::from_secs(2), async {
            loop {
                if let WsServerMessage::Candidate(c) = b.rx.recv().await.unwrap() {
                    break c;
                }
            }
        })
        .await
        .unwrap();

        assert_eq!(received.peer_id, a.client.id);
        assert_eq!(received.session_id, "sess-ice-1");
        assert_eq!(received.candidate, candidate_str);
        assert_eq!(received.sdp_mid.as_deref(), Some("0"));
        assert_eq!(received.sdp_mline_index, Some(0));
    }

    #[tokio::test]
    async fn rmsend_prefixed_health_and_ws_work() {
        let addr = spawn_server(ServerConfig::default()).await;
        let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        stream
            .write_all(b"GET /rmsend/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            .await
            .unwrap();
        let mut resp = String::new();
        stream.read_to_string(&mut resp).await.unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 OK"), "unexpected response: {resp}");
        assert!(resp.ends_with("ok"));

        let uri = format!("ws://{addr}/rmsend/v1/ws");
        let conn = SignalingConnection::connect(&uri, &peer_info("Prefix", "tok-p"))
            .await
            .unwrap();
        assert_eq!(conn.client.alias, "Prefix");
    }

    #[tokio::test]
    async fn binary_relay_streams_upload_first_and_download_first() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        async fn send_raw_http(
            addr: SocketAddr,
            method: &str,
            path: &str,
            token: &str,
            body: &[u8],
        ) -> String {
            let mut stream = tokio::net::TcpStream::connect(addr).await.unwrap();
            let req = format!(
                "{method} {path} HTTP/1.1\r\nHost: localhost\r\nX-Relay-Token: {token}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            stream.write_all(req.as_bytes()).await.unwrap();
            if !body.is_empty() {
                stream.write_all(body).await.unwrap();
            }
            let mut resp = String::new();
            stream.read_to_string(&mut resp).await.unwrap();
            resp
        }

        let mut cfg = ServerConfig::default();
        cfg.max_relay_file_bytes = 64;
        let addr = spawn_server(cfg).await;
        let payload = b"streamed-e2e-ciphertext-1234567890";

        // Case 1: POST starts first, GET attaches shortly after.
        let post1 = tokio::spawn(send_raw_http(
            addr,
            "POST",
            "/rmsend/v1/relay/transfer_001",
            "tok-secret-1",
            payload,
        ));
        tokio::time::sleep(Duration::from_millis(40)).await;
        let get1_resp = send_raw_http(
            addr,
            "GET",
            "/rmsend/v1/relay/transfer_001",
            "tok-secret-1",
            b"",
        )
        .await;
        let post1_resp = post1.await.unwrap();
        assert!(post1_resp.starts_with("HTTP/1.1 200 OK"), "post1: {post1_resp}");
        assert!(get1_resp.starts_with("HTTP/1.1 200 OK"), "get1: {get1_resp}");
        assert!(get1_resp.contains(std::str::from_utf8(payload).unwrap()), "get1: {get1_resp}");

        // Case 2: GET starts first, wrong token gets 403, valid POST succeeds.
        let get2 = tokio::spawn(send_raw_http(
            addr,
            "GET",
            "/rmsend/v1/relay/transfer_002",
            "tok-secret-2",
            b"",
        ));
        tokio::time::sleep(Duration::from_millis(40)).await;
        let bad_resp = send_raw_http(
            addr,
            "POST",
            "/rmsend/v1/relay/transfer_002",
            "wrong-token",
            payload,
        )
        .await;
        assert!(bad_resp.starts_with("HTTP/1.1 403"), "bad_resp: {bad_resp}");

        let post2_resp = send_raw_http(
            addr,
            "POST",
            "/rmsend/v1/relay/transfer_002",
            "tok-secret-2",
            payload,
        )
        .await;
        let get2_resp = get2.await.unwrap();
        assert!(post2_resp.starts_with("HTTP/1.1 200 OK"), "post2: {post2_resp}");
        assert!(get2_resp.starts_with("HTTP/1.1 200 OK"), "get2: {get2_resp}");
        assert!(get2_resp.contains(std::str::from_utf8(payload).unwrap()), "get2: {get2_resp}");

        // Case 3: payload larger than max_relay_file_bytes returns 413.
        let big = vec![b'x'; 128];
        let get3 = tokio::spawn(send_raw_http(
            addr,
            "GET",
            "/rmsend/v1/relay/transfer_003",
            "tok-secret-3",
            b"",
        ));
        tokio::time::sleep(Duration::from_millis(40)).await;
        let post3_resp = send_raw_http(
            addr,
            "POST",
            "/rmsend/v1/relay/transfer_003",
            "tok-secret-3",
            &big,
        )
        .await;
        let _ = get3.await;
        assert!(post3_resp.starts_with("HTTP/1.1 413"), "post3: {post3_resp}");
    }
}
