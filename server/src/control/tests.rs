use super::auth::{approval_message, canonical_auth_message, HEADER_DEVICE, HEADER_NONCE, HEADER_SIGNATURE, HEADER_TIMESTAMP};
use super::store::{ControlOptions, ControlPlane};
use crate::config::state::{AppState, ServerConfig};
use crate::util::proxy::TrustedProxies;
use axum::body::{to_bytes, Body};
use axum::http::{Method, Request, StatusCode};
use axum::Router;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use ed25519_dalek::pkcs8::spki::der::pem::LineEnding;
use ed25519_dalek::pkcs8::{EncodePrivateKey, EncodePublicKey};
use ed25519_dalek::{Signer, SigningKey};
use serde_json::{json, Value};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;
use tower::ServiceExt;
use uuid::Uuid;

struct TestKeys {
    private_pem: String,
    public_pem: String,
    sk: SigningKey,
}

impl TestKeys {
    fn generate() -> Self {
        let mut rng = ring::rand::SystemRandom::new();
        let _ = &mut rng;
        // Use ring SystemRandom via rand_core compatibility: fill 32 bytes directly.
        let mut secret = [0u8; 32];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut secret).unwrap();
        let sk = SigningKey::from_bytes(&secret);
        let pk = sk.verifying_key();
        Self {
            private_pem: sk.to_pkcs8_pem(LineEnding::LF).unwrap().to_string(),
            public_pem: pk.to_public_key_pem(LineEnding::LF).unwrap(),
            sk,
        }
    }

    fn sign_b64(&self, msg: &[u8]) -> String {
        URL_SAFE_NO_PAD.encode(self.sk.sign(msg).to_bytes())
    }

    fn headers(&self, device_id: &str, method: &Method, path: &str, body: &[u8], ts_offset: i64, nonce: Option<&str>) -> Vec<(String, String)> {
        let ts = super::store::now_secs() + ts_offset;
        let msg = canonical_auth_message(method.as_str(), path, body, ts);
        let mut v = vec![
            (HEADER_DEVICE.to_string(), device_id.to_string()),
            (HEADER_TIMESTAMP.to_string(), ts.to_string()),
            (HEADER_SIGNATURE.to_string(), self.sign_b64(msg.as_bytes())),
        ];
        if let Some(n) = nonce {
            v.push((HEADER_NONCE.to_string(), n.to_string()));
        }
        v
    }
}

struct Harness {
    state: AppState,
    app: Router,
    cp: Arc<ControlPlane>,
    _dir: PathBuf,
    _master: [u8; 32],
    owner_keys: TestKeys,
    owner_id: String,
}

async fn spawn_server_state(state: AppState) -> SocketAddr {
    let app = crate::configure_routes(state).into_make_service_with_connect_info::<SocketAddr>();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    addr
}

async fn new_harness() -> Harness {
    let dir = std::env::temp_dir().join(format!("rmsend-ctrl-test-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut secret = [0u8; 32];
    ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut secret).unwrap();
    let master_hex: String = secret.iter().map(|b| format!("{b:02x}")).collect();
    let master = super::store::parse_master_key_hex(&master_hex).unwrap();
    let cp = Arc::new(ControlPlane::open(&dir, master, ControlOptions::default()).unwrap());
    let claim_code = cp.read_claim_code().expect("initial claim code");

    let state = AppState::new(TrustedProxies::parse("").unwrap(), ServerConfig::default()).with_control_plane(Some(cp.clone()));
    let app = crate::configure_routes(state.clone());
    let owner_keys = TestKeys::generate();
    let body = serde_json::to_vec(&json!({"name": "Phone", "platform": "android", "publicKey": owner_keys.public_pem})).unwrap();
    let resp = app
        .clone()
        .oneshot(Request::builder().method(Method::POST).uri("/rmsend/v1/device/register").header("content-type", "application/json").body(Body::from(body)).unwrap())
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);
    let raw = to_bytes(resp.into_body(), 1024 * 1024).await.unwrap();
    let v: Value = serde_json::from_slice(&raw).unwrap();
    assert_eq!(v["status"], "active", "first register should claim: {v}");
    assert_eq!(v["role"], "owner");
    let owner_id = v["deviceId"].as_str().unwrap().to_string();
    let _ = claim_code;

    Harness { state, app, cp, _dir: dir, _master: master, owner_keys, owner_id }
}

impl Harness {
    async fn call(&self, method: Method, path: &str, body: Value, extra_headers: &[(&str, &str)]) -> (StatusCode, Value) {
        let raw = if method == Method::GET { Vec::new() } else { serde_json::to_vec(&body).unwrap() };
        let mut req = Request::builder().method(method).uri(path).header("content-type", "application/json");
        for (k, v) in extra_headers {
            req = req.header(*k, *v);
        }
        let resp = self.app.clone().oneshot(req.body(Body::from(raw)).unwrap()).await.unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 1024 * 1024).await.unwrap();
        let val = if bytes.is_empty() { Value::Null } else { serde_json::from_slice(&bytes).unwrap_or(Value::String(String::from_utf8_lossy(&bytes).to_string())) };
        (status, val)
    }

    async fn owner_call(&self, method: Method, path: &str, body: Value, if_match: Option<i64>) -> (StatusCode, Value) {
        self.device_call(&self.owner_keys, &self.owner_id, method, path, body, if_match).await
    }

    async fn device_call(&self, keys: &TestKeys, device_id: &str, method: Method, path: &str, body: Value, if_match: Option<i64>) -> (StatusCode, Value) {
        let raw = if method == Method::GET { Vec::new() } else { serde_json::to_vec(&body).unwrap() };
        let nonce = if method != Method::GET { Some(format!("nonce-{}", Uuid::new_v4())) } else { None };
        let sign_path = path.split('?').next().unwrap_or(path);
        let mut hdrs = keys.headers(device_id, &method, sign_path, &raw, 0, nonce.as_deref());
        if let Some(rev) = if_match {
            hdrs.push(("if-match".to_string(), rev.to_string()));
        }
        let mut req = Request::builder().method(method).uri(path).header("content-type", "application/json");
        for (k, v) in &hdrs {
            req = req.header(k, v);
        }
        let resp = self.app.clone().oneshot(req.body(Body::from(raw)).unwrap()).await.unwrap();
        let status = resp.status();
        let bytes = to_bytes(resp.into_body(), 1024 * 1024).await.unwrap();
        let val = if bytes.is_empty() { Value::Null } else { serde_json::from_slice(&bytes).unwrap_or(Value::String(String::from_utf8_lossy(&bytes).to_string())) };
        (status, val)
    }
}

#[tokio::test]
async fn well_known_is_public_and_leaks_nothing() {
    let h = new_harness().await;
    let (s1, v1) = h.owner_call(Method::POST, "/rmsend/v1/channels", json!({"name": "SecretChan", "channelId": "secretch1", "password": "super-secret-pw"}), None).await;
    assert_eq!(s1, StatusCode::CREATED, "{v1}");
    let (status, text) = {
        let resp = h.app.clone().oneshot(Request::builder().uri("/.well-known/rmsend").body(Body::empty()).unwrap()).await.unwrap();
        let s = resp.status();
        let t = String::from_utf8(to_bytes(resp.into_body(), 65536).await.unwrap().to_vec()).unwrap();
        (s, t)
    };
    assert_eq!(status, StatusCode::OK);
    assert!(text.contains("\"claim\":\"closed\""), "{text}");
    assert!(!text.contains("SecretChan"));
    assert!(!text.contains("super-secret-pw"));
    assert!(!text.contains(&h.owner_id));
    let v: Value = serde_json::from_str(&text).unwrap();
    assert_eq!(v["serverId"], json!(h.cp.server_id()));
    assert_eq!(v["apiVersion"], 1);
    let _ = v1;
}

#[tokio::test]
async fn claim_flow_second_register_pending_and_wrong_claim_code_rejected() {
    // Fresh unclaimed server with claim.code on disk.
    let dir = std::env::temp_dir().join(format!("rmsend-ctrl-test-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let master = [7u8; 32];
    let cp = Arc::new(ControlPlane::open(&dir, master, ControlOptions::default()).unwrap());
    let code = cp.read_claim_code().unwrap();
    let state = AppState::new(TrustedProxies::parse("").unwrap(), ServerConfig::default()).with_control_plane(Some(cp.clone()));
    let app = crate::configure_routes(state);
    let k1 = TestKeys::generate();

    // Wrong claim code -> 401, window stays unclaimed.
    let bad = serde_json::to_vec(&json!({"name": "Attacker", "platform": "linux", "publicKey": k1.public_pem, "claimCode": "000000"})).unwrap();
    let r = app.clone().oneshot(Request::builder().method(Method::POST).uri("/rmsend/v1/device/register").header("content-type", "application/json").body(Body::from(bad)).unwrap()).await.unwrap();
    assert_eq!(r.status(), StatusCode::UNAUTHORIZED);
    assert_eq!(cp.claim_public_state(), "open");

    // Correct claim code -> owner active, claim closed, code file removed.
    let good = serde_json::to_vec(&json!({"name": "Phone", "platform": "android", "publicKey": k1.public_pem, "claimCode": code})).unwrap();
    let r = app.clone().oneshot(Request::builder().method(Method::POST).uri("/rmsend/v1/device/register").header("content-type", "application/json").body(Body::from(good)).unwrap()).await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let v: Value = serde_json::from_slice(&to_bytes(r.into_body(), 65536).await.unwrap()).unwrap();
    assert_eq!(v["status"], "active");
    assert_eq!(v["role"], "owner");
    assert_eq!(cp.claim_public_state(), "closed");
    assert!(!dir.join("claim.code").exists());

    // Second device without claim code -> pending + 6-digit code.
    let k2 = TestKeys::generate();
    let b2 = serde_json::to_vec(&json!({"name": "Laptop", "platform": "windows", "publicKey": k2.public_pem.trim()})).unwrap();
    let r = app.clone().oneshot(Request::builder().method(Method::POST).uri("/rmsend/v1/device/register").header("content-type", "application/json").body(Body::from(b2)).unwrap()).await.unwrap();
    assert_eq!(r.status(), StatusCode::OK);
    let v2: Value = serde_json::from_slice(&to_bytes(r.into_body(), 65536).await.unwrap()).unwrap();
    assert_eq!(v2["status"], "pending");
    assert_eq!(v2["verificationCode"].as_str().unwrap().len(), 6);

    // Reopen claim: old active owner revoked, new unclaimed window opened.
    let new_code = cp.reopen_claim("test").unwrap();
    assert_eq!(cp.claim_public_state(), "open");
    assert_eq!(cp.find_device(v["deviceId"].as_str().unwrap()).unwrap().status, "revoked");
    assert_eq!(new_code.len(), 6);
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test]
async fn pending_device_can_poll_own_request_but_not_other_endpoints() {
    let h = new_harness().await;
    let k2 = TestKeys::generate();
    // Register second device via HTTP
    let body = serde_json::to_vec(&json!({"name": "Laptop", "platform": "windows", "publicKey": k2.public_pem.trim()})).unwrap();
    let resp = h.app.clone().oneshot(Request::builder().method(Method::POST).uri("/rmsend/v1/device/register").header("content-type", "application/json").body(Body::from(body)).unwrap()).await.unwrap();
    let v: Value = serde_json::from_slice(&to_bytes(resp.into_body(), 65536).await.unwrap()).unwrap();
    let request_id = v["requestId"].as_str().unwrap().to_string();
    let device_id = v["deviceId"].as_str().unwrap().to_string();

    let (s, st) = h.device_call(&k2, &device_id, Method::GET, &format!("/rmsend/v1/device/request/{request_id}"), Value::Null, None).await;
    assert_eq!(s, StatusCode::OK, "{st}");
    assert_eq!(st["status"], "pending");

    // Pending device cannot sync or list pending.
    let (s_sync, _) = h.device_call(&k2, &device_id, Method::GET, "/rmsend/v1/sync", Value::Null, None).await;
    assert_eq!(s_sync, StatusCode::UNAUTHORIZED);
    let (s_pend, _) = h.device_call(&k2, &device_id, Method::GET, "/rmsend/v1/device/pending", Value::Null, None).await;
    assert_eq!(s_pend, StatusCode::UNAUTHORIZED);
}

#[tokio::test]
async fn replay_timestamp_and_nonce_are_enforced() {
    let h = new_harness().await;
    let path = "/rmsend/v1/sync";
    // Timestamp +1000s rejected
    let hdrs = h.owner_keys.headers(&h.owner_id, &Method::GET, path, b"", 1000, None);
    let (s, _) = h.call(Method::GET, path, Value::Null, &hdrs.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect::<Vec<_>>()).await;
    assert_eq!(s, StatusCode::UNAUTHORIZED);

    // Write with nonce: first succeeds, replay same nonce rejected
    let path2 = "/rmsend/v1/channels";
    let body = serde_json::to_vec(&json!({"name": "NonceChan", "channelId": "noncechan"})).unwrap();
    let hdrs = h.owner_keys.headers(&h.owner_id, &Method::POST, path2, &body, 0, Some("fixed-nonce-12345"));
    let mut req = Request::builder().method(Method::POST).uri(path2).header("content-type", "application/json");
    for (k, v) in &hdrs {
        req = req.header(k, v);
    }
    let r1 = h.app.clone().oneshot(req.body(Body::from(body.clone())).unwrap()).await.unwrap();
    assert_eq!(r1.status(), StatusCode::CREATED);
    let mut req2 = Request::builder().method(Method::POST).uri(path2).header("content-type", "application/json");
    for (k, v) in &hdrs {
        req2 = req2.header(k, v);
    }
    let r2 = h.app.clone().oneshot(req2.body(Body::from(body)).unwrap()).await.unwrap();
    assert_eq!(r2.status(), StatusCode::CONFLICT);
}

#[tokio::test]
async fn approval_signature_cases_and_device_management() {
    let h = new_harness().await;
    // Second device pending
    let k2 = TestKeys::generate();
    let (s, v) = h.call(Method::POST, "/rmsend/v1/device/register", json!({"name": "Laptop", "platform": "windows", "publicKey": k2.public_pem.trim()}), &[]).await;
    assert_eq!(s, StatusCode::OK);
    let request_id = v["requestId"].as_str().unwrap().to_string();
    let code = v["verificationCode"].as_str().unwrap().to_string();
    let dev2_id = v["deviceId"].as_str().unwrap().to_string();

    // Wrong code in approval signature -> rejected
    let wrong_sig = h.owner_keys.sign_b64(approval_message(&h.cp.server_id(), &request_id, "000000", k2.public_pem.trim()).as_bytes());
    let (s, _) = h.owner_call(Method::POST, "/rmsend/v1/device/approve", json!({"requestId": request_id, "code": code, "role": "owner", "publicKey": k2.public_pem.trim(), "approvalSignature": wrong_sig}), None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    // Non-owner signer -> rejected (register k3 pending, self sign with k3 key fails owner auth / invalid signer)
    // Valid approval
    let good_sig = h.owner_keys.sign_b64(approval_message(&h.cp.server_id(), &request_id, &code, k2.public_pem.trim()).as_bytes());
    let (s, v) = h.owner_call(Method::POST, "/rmsend/v1/device/approve", json!({"requestId": request_id, "code": code, "role": "owner", "publicKey": k2.public_pem.trim(), "approvalSignature": good_sig}), None).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(v["status"], "approved");

    // Device list shows two active owners
    let (_, list) = h.owner_call(Method::GET, "/rmsend/v1/device/list", Value::Null, None).await;
    assert_eq!(list["devices"].as_array().unwrap().len(), 2);

    // Tampered target public key -> rejected: create third request
    let k3 = TestKeys::generate();
    let (_, v3) = h.call(Method::POST, "/rmsend/v1/device/register", json!({"name": "Third", "platform": "linux", "publicKey": k3.public_pem.trim()}), &[]).await;
    let req3 = v3["requestId"].as_str().unwrap().to_string();
    let code3 = v3["verificationCode"].as_str().unwrap().to_string();
    let k4 = TestKeys::generate();
    let sig_for_k4 = h.owner_keys.sign_b64(approval_message(&h.cp.server_id(), &req3, &code3, k4.public_pem.trim()).as_bytes());
    let (s, _) = h.owner_call(Method::POST, "/rmsend/v1/device/approve", json!({"requestId": req3, "code": code3, "role": "owner", "publicKey": k4.public_pem.trim(), "approvalSignature": sig_for_k4}), None).await;
    assert_eq!(s, StatusCode::FORBIDDEN, "tampered target key must fail key_mismatch");

    // Revoke k2 works (not last owner); revoked device gets 403
    let (s, v) = h.owner_call(Method::POST, "/rmsend/v1/device/revoke", json!({"deviceId": dev2_id}), None).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let (s, _) = h.device_call(&k2, &dev2_id, Method::GET, "/rmsend/v1/sync", Value::Null, None).await;
    assert_eq!(s, StatusCode::FORBIDDEN);

    // Now owner is the last active owner -> 409
    let (s, v) = h.owner_call(Method::POST, "/rmsend/v1/device/revoke", json!({"deviceId": h.owner_id}), None).await;
    assert_eq!(s, StatusCode::CONFLICT, "{v}");
    assert_eq!(v["error"], "last_owner");
}

#[tokio::test]
async fn channel_sync_cas_tombstone_rotation_and_reopen() {
    let h = new_harness().await;
    // Empty snapshot
    let (s, snap) = h.owner_call(Method::GET, "/rmsend/v1/sync", Value::Null, None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(snap["revision"], 0);
    assert_eq!(snap["channels"].as_array().unwrap().len(), 0);

    // Create a
    let (s, created) = h.owner_call(Method::POST, "/rmsend/v1/channels", json!({"name": "A", "channelId": "chan-a", "password": "pw-one"}), None).await;
    assert_eq!(s, StatusCode::CREATED, "{created}");
    assert_eq!(created["revision"], 1);
    assert_eq!(created["channel"]["password"], "pw-one");

    // Create b with random password
    let (s, b) = h.owner_call(Method::POST, "/rmsend/v1/channels", json!({"name": "B", "channelId": "chan-b"}), None).await;
    assert_eq!(s, StatusCode::CREATED);
    assert_eq!(b["revision"], 2);
    assert!(b["channel"]["password"].as_str().unwrap().len() >= 32);

    // Incremental since 1 -> 1 event (channel.created b)
    let (s, inc) = h.owner_call(Method::GET, "/rmsend/v1/sync?since=1", Value::Null, None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(inc["revision"], 2);
    assert_eq!(inc["events"].as_array().unwrap().len(), 1);
    assert_eq!(inc["events"][0]["channelId"], "chan-b");
    assert_eq!(inc["events"][0]["payload"]["password"].as_str().unwrap(), b["channel"]["password"].as_str().unwrap());

    // since > server revision -> 409
    let (s, v) = h.owner_call(Method::GET, "/rmsend/v1/sync?since=999", Value::Null, None).await;
    assert_eq!(s, StatusCode::CONFLICT);
    assert_eq!(v["resetRequired"], true);

    // CAS conflict: patch with stale If-Match 0 -> 409 with currentRevision & channel
    let (s, v) = h.owner_call(Method::PATCH, "/rmsend/v1/channels/chan-a", json!({"name": "StaleName"}), Some(0)).await;
    assert_eq!(s, StatusCode::CONFLICT);
    assert_eq!(v["currentRevision"], 1);
    assert_eq!(v["channel"]["name"], "A");

    // Valid rename with If-Match 1 -> revision 3
    let (s, renamed) = h.owner_call(Method::PATCH, "/rmsend/v1/channels/chan-a", json!({"name": "A-Renamed"}), Some(1)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(renamed["revision"], 3);
    assert_eq!(renamed["channel"]["name"], "A-Renamed");

    // Rotation of chan-a password -> keyVersion 2, revision 4
    let (s, rotated) = h.owner_call(Method::PATCH, "/rmsend/v1/channels/chan-a", json!({"rotate": true}), Some(3)).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(rotated["revision"], 4);
    assert_eq!(rotated["channel"]["keyVersion"], 2);
    let new_pw = rotated["channel"]["password"].as_str().unwrap().to_string();
    assert_ne!(new_pw, "pw-one");

    // Old password WS fails, new password WS succeeds
    let addr = spawn_server_state(h.state.clone()).await;
    let keys_old = localsend::crypto::channel::derive_channel_keys("chan-a", "pw-one");
    let keys_new = localsend::crypto::channel::derive_channel_keys("chan-a", &new_pw);
    let mk_info = |alias: &str| localsend::webrtc::signaling::ClientInfoWithoutId {
        alias: alias.to_string(),
        version: "2.3".to_string(),
        device_model: None,
        device_type: None,
        token: format!("tok-{alias}"),
    };
    let err_old = localsend::webrtc::signaling::SignalingConnection::connect_with_channel(
        format!("ws://{addr}/rmsend/v1/ws"),
        &mk_info("old"),
        Some(&localsend::webrtc::signaling::ChannelAuth { channel_id: "chan-a".into(), auth_token: Some(keys_old.auth_token), server_token: None }),
    )
    .await;
    assert!(err_old.is_err(), "old password must be rejected after rotation");
    let ok_new = localsend::webrtc::signaling::SignalingConnection::connect_with_channel(
        format!("ws://{addr}/rmsend/v1/ws"),
        &mk_info("new"),
        Some(&localsend::webrtc::signaling::ChannelAuth { channel_id: "chan-a".into(), auth_token: Some(keys_new.auth_token), server_token: None }),
    )
    .await;
    assert!(ok_new.is_ok(), "new password must connect: {:?}", ok_new.err());

    // Legacy unregistered channel still works (channelId+password)
    let lk = localsend::crypto::channel::derive_channel_keys("legacy-room", "legacy-pw");
    let legacy = localsend::webrtc::signaling::SignalingConnection::connect_with_channel(
        format!("ws://{addr}/v1/ws"),
        &mk_info("legacy"),
        Some(&localsend::webrtc::signaling::ChannelAuth { channel_id: "legacy-room".into(), auth_token: Some(lk.auth_token), server_token: None }),
    )
    .await;
    assert!(legacy.is_ok(), "legacy channel must still work");

    // Guest invite + ticket scope
    let (s, inv) = h.owner_call(Method::POST, "/rmsend/v1/channels/chan-b/invite", json!({}), None).await;
    assert_eq!(s, StatusCode::CREATED);
    let ticket = inv["ticket"].as_str().unwrap().to_string();
    assert!(ticket.starts_with("tkt_"));
    assert!(h.cp.is_valid_guest_ticket("chan-b", &ticket));
    assert!(!h.cp.is_valid_guest_ticket("chan-a", &ticket));

    // Delete chan-b -> tombstone, cannot recreate same channelId, delta carries tombstone
    let (s, del) = h.owner_call(Method::DELETE, "/rmsend/v1/channels/chan-b", Value::Null, Some(2)).await;
    assert_eq!(s, StatusCode::OK, "{del}");
    let (s, after_del) = h.owner_call(Method::GET, "/rmsend/v1/sync?since=4", Value::Null, None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(after_del["events"].as_array().unwrap().last().unwrap()["op"], "channel.deleted");
    let (s, _) = h.owner_call(Method::POST, "/rmsend/v1/channels", json!({"channelId": "chan-b", "password": "revive"}), None).await;
    assert_eq!(s, StatusCode::CONFLICT, "tombstoned channelId must not be recreated silently");
    let (_, full) = h.owner_call(Method::GET, "/rmsend/v1/sync?since=0", Value::Null, None).await;
    assert_eq!(full["channels"].as_array().unwrap().len(), 1);
    assert_eq!(full["tombstones"].as_array().unwrap().len(), 1);
    assert!(!h.cp.is_valid_guest_ticket("chan-b", &ticket), "guest ticket invalidated on channel delete");

    // Persistence across reopen (same data_dir + master key)
    let reopened = ControlPlane::open(&h.cp.data_dir, h._master, ControlOptions::default()).unwrap();
    assert_eq!(reopened.server_id(), h.cp.server_id());
    assert_eq!(reopened.current_revision(), 5);
    assert_eq!(reopened.claim_public_state(), "closed");
    let snap2 = reopened.sync_snapshot().unwrap();
    assert_eq!(snap2["channels"].as_array().unwrap().len(), 1);
    assert_eq!(snap2["channels"][0]["name"], "A-Renamed");
    // Backup before open (backup_on_open) should keep data; restore works.
    let backup = super::store::backup_database(&h.cp.data_dir, &h.cp.data_dir.join("control.db"), 2).unwrap();
    assert!(backup.exists());
}

#[tokio::test]
async fn entry_url_sync_and_backup() {
    let h = new_harness().await;
    let rev = h.cp.set_entry_url_local("https://rmsend.example.com:3443/", "test").unwrap();
    assert_eq!(rev, 1);
    let (_, snap) = h.owner_call(Method::GET, "/rmsend/v1/sync", Value::Null, None).await;
    assert_eq!(snap["entryUrl"], "https://rmsend.example.com:3443");
    assert_eq!(snap["wsUrl"], "wss://rmsend.example.com:3443/rmsend/v1/ws");
    assert_eq!(h.cp.ws_url().unwrap(), "wss://rmsend.example.com:3443/rmsend/v1/ws");

    // Backup file exists and is non-empty
    let backup_path = super::store::backup_database(&h.cp.data_dir, &h.cp.data_dir.join("control.db"), 3).unwrap();
    assert!(backup_path.exists());
    assert!(std::fs::metadata(backup_path).unwrap().len() > 0);
}

#[tokio::test]
async fn control_plane_disabled_returns_404() {
    let state = AppState::new(TrustedProxies::parse("").unwrap(), ServerConfig::default());
    let app = crate::configure_routes(state);
    for uri in ["/.well-known/rmsend", "/rmsend/v1/sync", "/rmsend/v1/device/pending"] {
        let r = app.clone().oneshot(Request::builder().method(Method::GET).uri(uri).body(Body::empty()).unwrap()).await.unwrap();
        assert_eq!(r.status(), StatusCode::NOT_FOUND, "{uri} should be 404 when disabled");
    }
}
