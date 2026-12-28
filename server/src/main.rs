use crate::controller::ws_controller;
use axum::http::StatusCode;
use axum::routing::get;
use axum::Router;
use std::net::SocketAddr;

mod config;
mod controller;
mod util;

#[tokio::main]
async fn main() {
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

pub fn configure_routes(app_state: config::state::AppState) -> Router {
    Router::new()
        .route("/health", get(health_handler))
        .route("/v1/ws", get(ws_controller::ws_handler))
        .with_state(app_state)
}

async fn health_handler() -> (StatusCode, &'static str) {
    (StatusCode::OK, "ok")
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
        config.max_offline_messages_per_channel = 45;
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

        for i in 0..40 {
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
            while count < 40 {
                if let Some(WsServerMessage::RelayText(m)) = receiver.rx.recv().await {
                    assert!(m.offline);
                    count += 1;
                }
            }
        })
        .await
        .expect("timed out replaying > PEER_CHANNEL_CAPACITY offline messages");
        assert_eq!(count, 40);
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
}
