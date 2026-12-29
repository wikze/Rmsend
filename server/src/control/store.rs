//! Server-side control plane: persistent device identity, channel registry and
//! configuration events. All functions here are synchronous and fast (local
//! SQLite + in-process crypto); the data plane (relay) never touches this.

use crate::config::error::AppError;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use ed25519_dalek::pkcs8::DecodePublicKey;
use ed25519_dalek::VerifyingKey;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::mpsc;
use uuid::Uuid;

pub const API_VERSION: i64 = 1;
pub const SCHEMA_VERSION: i64 = 1;
const PW_AAD: &[u8] = b"rmsend-channel-password:v1";
const PW_PREFIX: &str = "v1:";
const CHANNEL_ID_ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

/// Errors returned by the control plane HTTP handlers. Bodies are JSON:
/// `{"error": "<stable_code>", "message": "<human readable>", ...extra}`.
#[derive(Debug)]
pub struct ControlError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
    pub extra: Option<Value>,
}

impl ControlError {
    pub fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
            extra: None,
        }
    }

    pub fn with_extra(mut self, extra: Value) -> Self {
        self.extra = Some(extra);
        self
    }

    pub fn unauthorized() -> Self {
        // Intentionally indistinguishable between "unknown device" and "bad signature".
        Self::new(StatusCode::UNAUTHORIZED, "unauthorized", "设备认证失败")
    }

    pub fn forbidden(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::FORBIDDEN, code, message)
    }

    pub fn bad_request(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, code, message)
    }

    pub fn not_found(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::NOT_FOUND, code, message)
    }

    pub fn conflict(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::CONFLICT, code, message)
    }
}

impl From<rusqlite::Error> for ControlError {
    fn from(err: rusqlite::Error) -> Self {
        tracing::error!("control store error: {err}");
        Self::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "服务器内部错误")
    }
}

impl IntoResponse for ControlError {
    fn into_response(self) -> Response {
        let mut body = json!({"error": self.code, "message": self.message});
        if let (Some(Value::Object(extra)), Some(obj)) = (self.extra, body.as_object_mut()) {
            for (k, v) in extra {
                obj.insert(k, v);
            }
        }
        (self.status, axum::Json(body)).into_response()
    }
}

pub fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn sha256_hex_bytes(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn random_bytes(n: usize) -> Vec<u8> {
    let mut buf = vec![0u8; n];
    SystemRandom::new()
        .fill(&mut buf)
        .expect("system RNG unavailable");
    buf
}

fn random_code6() -> String {
    let n = u32::from_be_bytes(random_bytes(4).try_into().unwrap()) % 1_000_000;
    format!("{n:06}")
}

fn random_channel_id() -> String {
    let bytes = random_bytes(10);
    bytes.iter().map(|b| CHANNEL_ID_ALPHABET[(*b as usize) % CHANNEL_ID_ALPHABET.len()] as char).collect()
}

fn random_password() -> String {
    URL_SAFE_NO_PAD.encode(random_bytes(32))
}

fn random_ticket() -> String {
    format!("tkt_{}", URL_SAFE_NO_PAD.encode(random_bytes(32)))
}

/// Options for opening the control-plane database.
#[derive(Clone, Debug)]
pub struct ControlOptions {
    pub request_ttl: Duration,
    pub timestamp_tolerance: Duration,
    pub backup_on_open: bool,
    pub backup_keep: usize,
    pub probe_ports: Vec<u16>,
}

impl Default for ControlOptions {
    fn default() -> Self {
        Self {
            request_ttl: Duration::from_secs(600),
            timestamp_tolerance: Duration::from_secs(300),
            backup_on_open: false,
            backup_keep: 7,
            probe_ports: vec![3443, 443],
        }
    }
}

#[derive(Clone, Debug)]
pub struct DeviceRecord {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub public_key: String,
    pub role: String,
    pub status: String,
    pub created_at: i64,
    pub approved_at: Option<i64>,
    pub approved_by: Option<String>,
    pub revoked_at: Option<i64>,
}

impl DeviceRecord {
    pub fn to_public_json(&self) -> Value {
        json!({
            "deviceId": self.id,
            "name": self.name,
            "platform": self.platform,
            "role": self.role,
            "status": self.status,
            "createdAt": self.created_at,
            "approvedAt": self.approved_at,
            "approvedBy": self.approved_by,
            "revokedAt": self.revoked_at,
        })
    }
}

pub enum ChannelAuthLookup {
    NotFound,
    Deleted,
    Active { auth_hash: [u8; 32], password: String },
}

pub struct ControlPlane {
    pub data_dir: PathBuf,
    db: Mutex<Connection>,
    master_key: [u8; 32],
    pub options: ControlOptions,
    subscribers: Mutex<HashMap<String, Vec<(u64, mpsc::Sender<String>)>>>,
    next_sub_id: AtomicU64,
    password_changed_tx: tokio::sync::broadcast::Sender<String>,
}

impl ControlPlane {
    /// Opens (creating if needed) the control database in `data_dir`.
    pub fn open(data_dir: &Path, master_key: [u8; 32], options: ControlOptions) -> anyhow::Result<Self> {
        fs::create_dir_all(data_dir)?;
        let db_path = data_dir.join("control.db");
        if options.backup_on_open && db_path.exists() && fs::metadata(&db_path).map(|m| m.len() > 0).unwrap_or(false) {
            if let Err(err) = backup_database(data_dir, &db_path, options.backup_keep) {
                tracing::warn!("control.db backup failed: {err}");
            }
        }
        let conn = Connection::open(&db_path)?;
        conn.busy_timeout(Duration::from_millis(5000))?;
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             PRAGMA synchronous=NORMAL;
             PRAGMA foreign_keys=ON;",
        )?;
        let (password_changed_tx, _) = tokio::sync::broadcast::channel(16);
        let plane = Self {
            data_dir: data_dir.to_path_buf(),
            db: Mutex::new(conn),
            master_key,
            options,
            subscribers: Mutex::new(HashMap::new()),
            next_sub_id: AtomicU64::new(1),
            password_changed_tx,
        };
        plane.migrate()?;
        plane.ensure_initial_state()?;
        Ok(plane)
    }

    pub fn subscribe_password_changes(&self) -> tokio::sync::broadcast::Receiver<String> {
        self.password_changed_tx.subscribe()
    }

    fn migrate(&self) -> anyhow::Result<()> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        tx.execute_batch(SCHEMA_SQL)?;
        let current: Option<String> = tx
            .query_row("SELECT value FROM meta WHERE key='schema_version'", [], |r| r.get(0))
            .optional()?;
        let current = current.and_then(|v| v.parse::<i64>().ok()).unwrap_or(0);
        if current > SCHEMA_VERSION {
            anyhow::bail!("control.db schema_version {current} is newer than supported {SCHEMA_VERSION}");
        }
        if current < SCHEMA_VERSION {
            tx.execute(
                "INSERT INTO meta(key, value) VALUES('schema_version', ?1)
                 ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                params![SCHEMA_VERSION.to_string()],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    fn ensure_initial_state(&self) -> anyhow::Result<()> {
        {
            let mut conn = self.db.lock().unwrap();
            let tx = conn.transaction()?;
            let server_id: Option<String> = tx
                .query_row("SELECT value FROM meta WHERE key='server_id'", [], |r| r.get(0))
                .optional()?;
            if server_id.is_none() {
                tx.execute("INSERT INTO meta(key, value) VALUES('server_id', ?1)", params![Uuid::new_v4().to_string()])?;
            }
            tx.execute("INSERT OR IGNORE INTO meta(key, value) VALUES('config_revision', '0')", [])?;
            let claim: Option<(String, Option<String>)> = tx
                .query_row("SELECT status, claim_token_hash FROM claim_state WHERE id=1", [], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .optional()?;
            match claim {
                None => {
                    let code = random_code6();
                    let hash = sha256_hex_bytes(code.as_bytes());
                    tx.execute(
                        "INSERT INTO claim_state(id, status, opened_at, closed_at, claimed_by, claim_token_hash)
                         VALUES(1, 'unclaimed', ?1, NULL, NULL, ?2)",
                        params![now_secs(), hash],
                    )?;
                    tx.commit()?;
                    drop(conn);
                    write_private_file(&self.data_dir.join("claim.code"), &format!("{code}\n"))?;
                }
                Some((status, hash)) if status == "unclaimed" => {
                    let code_path = self.data_dir.join("claim.code");
                    let file_code = fs::read_to_string(&code_path).ok().map(|s| s.trim().to_string());
                    let valid_file = match (&file_code, &hash) {
                        (Some(c), Some(h)) if !c.is_empty() => &sha256_hex_bytes(c.as_bytes()) == h,
                        _ => false,
                    };
                    if !valid_file {
                        let code = random_code6();
                        let new_hash = sha256_hex_bytes(code.as_bytes());
                        tx.execute("UPDATE claim_state SET claim_token_hash=?1 WHERE id=1", params![new_hash])?;
                        tx.commit()?;
                        drop(conn);
                        write_private_file(&code_path, &format!("{code}\n"))?;
                    } else {
                        tx.commit()?;
                    }
                }
                Some(_) => {
                    // Claimed: never leave a usable claim code on disk.
                    let code_path = self.data_dir.join("claim.code");
                    let _ = fs::remove_file(&code_path);
                    tx.commit()?;
                }
            }
        }
        Ok(())
    }

    fn meta(&self, key: &str) -> Option<String> {
        let conn = self.db.lock().unwrap();
        conn.query_row("SELECT value FROM meta WHERE key=?1", params![key], |r| r.get(0)).optional().ok().flatten()
    }

    pub fn server_id(&self) -> String {
        self.server_id_conn(&self.db.lock().unwrap())
    }

    pub fn current_revision(&self) -> i64 {
        self.revision_conn(&self.db.lock().unwrap())
    }

    pub fn entry_url(&self) -> Option<String> {
        self.entry_url_conn(&self.db.lock().unwrap())
    }

    fn server_id_conn(&self, conn: &Connection) -> String {
        conn.query_row("SELECT value FROM meta WHERE key='server_id'", [], |r| r.get(0)).optional().ok().flatten().unwrap_or_default()
    }

    fn revision_conn(&self, conn: &Connection) -> i64 {
        conn.query_row("SELECT value FROM meta WHERE key='config_revision'", [], |r| r.get::<_, String>(0)).optional().ok().flatten().and_then(|v| v.parse().ok()).unwrap_or(0)
    }

    fn entry_url_conn(&self, conn: &Connection) -> Option<String> {
        conn.query_row("SELECT value FROM meta WHERE key='active_entry_url'", [], |r| r.get::<_, String>(0)).optional().ok().flatten().filter(|s| !s.trim().is_empty())
    }

    pub fn ws_url(&self) -> Option<String> {
        ws_url_from_entry(self.entry_url().as_deref()?)
    }

    pub fn probe_ports(&self) -> &[u16] {
        &self.options.probe_ports
    }

    pub fn claim_public_state(&self) -> &'static str {
        let conn = self.db.lock().unwrap();
        let row: Option<(String, Option<i64>)> = conn
            .query_row("SELECT status, opened_at FROM claim_state WHERE id=1", [], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()
            .ok()
            .flatten();
        match row {
            Some((status, Some(_))) if status == "unclaimed" => "open",
            _ => "closed",
        }
    }

    pub fn capabilities(&self) -> Value {
        json!({
            "apiVersion": API_VERSION,
            "controlPlane": true,
            "configSync": true,
            "deviceAuth": "ed25519-v1",
            "ownerApproval": "v1",
            "channelKeyEnvelope": "server-managed-v1",
            "guestTickets": true,
            "channelRotation": true,
            "entryUrlUpdate": true,
            "probePorts": self.probe_ports(),
            "probePath": "/.well-known/rmsend",
        })
    }

    /// Public, unauthenticated capability document. Contains no channels,
    /// devices, keys or claim codes.
    pub fn well_known(&self, relay_max_bytes: u64) -> Value {
        self.well_known_with_fallback(relay_max_bytes, None)
    }

    pub fn well_known_with_fallback(&self, relay_max_bytes: u64, request_base_entry: Option<&str>) -> Value {
        let entry = self.entry_url().or_else(|| request_base_entry.map(str::to_string));
        let ws = self.ws_url().or_else(|| entry.as_deref().and_then(ws_url_from_entry));
        json!({
            "name": "Rmsend",
            "serverId": self.server_id(),
            "apiVersion": API_VERSION,
            "wsUrl": ws,
            "entryUrl": entry,
            "relayMaxBytes": relay_max_bytes,
            "claim": self.claim_public_state(),
            "capabilities": self.capabilities(),
        })
    }

    // ---- encryption -------------------------------------------------------

    fn key(&self) -> LessSafeKey {
        LessSafeKey::new(UnboundKey::new(&AES_256_GCM, &self.master_key).expect("32-byte AES key"))
    }

    fn encrypt_password(&self, password: &str) -> Result<String, ControlError> {
        let mut nonce_bytes = [0u8; 12];
        SystemRandom::new()
            .fill(&mut nonce_bytes)
            .map_err(|_| ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "RNG 不可用"))?;
        let nonce = Nonce::assume_unique_for_key(nonce_bytes);
        let mut in_out = password.as_bytes().to_vec();
        self
            .key()
            .seal_in_place_append_tag(nonce, Aad::from(PW_AAD), &mut in_out)
            .map_err(|_| ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "加密失败"))?;
        let mut out = nonce_bytes.to_vec();
        out.extend_from_slice(&in_out);
        Ok(format!("{PW_PREFIX}{}", URL_SAFE_NO_PAD.encode(out)))
    }

    fn decrypt_password(&self, stored: &str) -> Result<String, ControlError> {
        let Some(b64) = stored.strip_prefix(PW_PREFIX) else {
            return Err(ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "密文格式无效"));
        };
        let mut raw = URL_SAFE_NO_PAD
            .decode(b64)
            .map_err(|_| ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "密文损坏"))?;
        if raw.len() < 12 + 16 {
            return Err(ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "密文损坏"));
        }
        let nonce_bytes: [u8; 12] = raw[..12].try_into().unwrap();
        let mut ct = raw.split_off(12);
        let nonce = Nonce::assume_unique_for_key(nonce_bytes);
        let plain = self
            .key()
            .open_in_place(nonce, Aad::from(PW_AAD), &mut ct)
            .map_err(|_| ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "解密失败"))?;
        String::from_utf8(plain.to_vec())
            .map_err(|_| ControlError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "密文编码无效"))
    }

    // ---- subscribers / pushes ---------------------------------------------

    fn push_raw(&self, device_filter: Option<&str>, payload: &Value) {
        let text = payload.to_string();
        let subs = self.subscribers.lock().unwrap();
        for (device_id, list) in subs.iter() {
            if let Some(only) = device_filter {
                if device_id != only {
                    continue;
                }
            }
            for (_, tx) in list {
                let _ = tx.try_send(text.clone());
            }
        }
    }

    fn push_config_changed(&self, revision: i64) {
        self.push_raw(None, &json!({"type": "config.changed", "revision": revision}));
    }

    pub fn register_subscriber(&self, device_id: &str, tx: mpsc::Sender<String>) -> u64 {
        let id = self.next_sub_id.fetch_add(1, Ordering::Relaxed);
        self.subscribers.lock().unwrap().entry(device_id.to_string()).or_default().push((id, tx));
        id
    }

    pub fn unregister_subscriber(&self, device_id: &str, sub_id: u64) {
        let mut subs = self.subscribers.lock().unwrap();
        if let Some(list) = subs.get_mut(device_id) {
            list.retain(|(id, _)| *id != sub_id);
            if list.is_empty() {
                subs.remove(device_id);
            }
        }
    }

    fn is_owner_subscribed(&self, device_id: &str) -> bool {
        self.subscribers.lock().unwrap().contains_key(device_id)
    }

    fn close_subscribers(&self, device_id: &str) {
        self.subscribers.lock().unwrap().remove(device_id);
    }

    // ---- devices ----------------------------------------------------------

    fn device_by_id(conn: &Connection, id: &str) -> rusqlite::Result<Option<DeviceRecord>> {
        conn.query_row(
            "SELECT id, name, platform, public_key, role, status, created_at, approved_at, approved_by, revoked_at
             FROM devices WHERE id=?1",
            params![id],
            row_to_device,
        )
        .optional()
    }

    pub fn find_device(&self, id: &str) -> Option<DeviceRecord> {
        let conn = self.db.lock().unwrap();
        Self::device_by_id(&conn, id).ok().flatten()
    }

    pub fn is_valid_guest_ticket(&self, channel_id: &str, token: &str) -> bool {
        if !token.starts_with("tkt_") {
            return false;
        }
        let hash = sha256_hex_bytes(token.as_bytes());
        let conn = self.db.lock().unwrap();
        let now = now_secs();
        conn.query_row(
            "SELECT 1 FROM channel_members m JOIN channels c ON c.channel_id = m.channel_id
             WHERE m.channel_id=?1 AND m.ticket_hash=?2 AND m.role='guest'
               AND m.revoked_at IS NULL AND (m.expires_at IS NULL OR m.expires_at > ?3)
               AND c.deleted_at IS NULL",
            params![channel_id, hash, now],
            |_| Ok(()),
        )
        .optional()
        .ok()
        .flatten()
        .is_some()
    }

    /// Looks up the expected channel password hash from the registry.
    pub fn channel_auth_lookup(&self, channel_id: &str) -> ChannelAuthLookup {
        let row: Option<(String, Option<i64>)> = {
            let conn = self.db.lock().unwrap();
            conn.query_row("SELECT password_ct, deleted_at FROM channels WHERE channel_id=?1", params![channel_id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()
            .ok()
            .flatten()
        };
        let Some((password_ct, deleted_at)) = row else {
            return ChannelAuthLookup::NotFound;
        };
        if deleted_at.is_some() {
            return ChannelAuthLookup::Deleted;
        }
        match self.decrypt_password(&password_ct) {
            Ok(password) => {
                let keys = localsend::crypto::channel::derive_channel_keys(channel_id, &password);
                let digest = Sha256::digest(keys.auth_token.as_bytes());
                let mut auth_hash = [0u8; 32];
                auth_hash.copy_from_slice(&digest);
                ChannelAuthLookup::Active { auth_hash, password }
            }
            Err(_) => ChannelAuthLookup::Deleted,
        }
    }

    /// Consumes a nonce for replay protection. Returns false when already used.
    pub fn consume_nonce(&self, nonce: &str, device_id: &str) -> bool {
        let conn = self.db.lock().unwrap();
        let now = now_secs();
        let _ = conn.execute("DELETE FROM nonces WHERE expires_at <= ?1", params![now]);
        conn.execute(
            "INSERT OR IGNORE INTO nonces(nonce, device_id, expires_at) VALUES(?1, ?2, ?3)",
            params![nonce, device_id, now + 700],
        )
        .map(|n| n == 1)
        .unwrap_or(false)
    }

    fn audit(conn: &Connection, actor: Option<&str>, action: &str, detail: &str) -> rusqlite::Result<()> {
        conn.execute(
            "INSERT INTO audit_log(at, actor, action, detail) VALUES(?1, ?2, ?3, ?4)",
            params![now_secs(), actor, action, detail],
        )?;
        Ok(())
    }

    /// Registers a device. First device while the claim window is open becomes
    /// the owner; afterwards new keys are queued as pending requests.
    pub fn register_device(
        &self,
        name: &str,
        platform: &str,
        public_key: &str,
        claim_code: Option<&str>,
    ) -> Result<Value, ControlError> {
        let public_key = public_key.trim().replace("\r\n", "\n");
        VerifyingKey::from_public_key_pem(&public_key)
            .map_err(|_| ControlError::bad_request("invalid_public_key", "公钥不是有效的 Ed25519 SPKI PEM"))?;
        let name: String = {
            let n = name.trim();
            let n = if n.is_empty() { "未命名设备" } else { n };
            n.chars().take(64).collect()
        };
        let platform: String = {
            let p = platform.trim().to_ascii_lowercase();
            let p: String = p.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-').take(32).collect();
            if p.is_empty() {
                "unknown".to_string()
            } else {
                p
            }
        };
        let supplied_code = claim_code.map(|c| c.trim().to_string()).filter(|c| !c.is_empty());

        let mut events: Vec<(&'static str, Value)> = Vec::new();
        let result: Result<(Value, bool), ControlError> = (|| {
            let mut conn = self.db.lock().unwrap();
            let tx = conn.transaction()?;
            let now = now_secs();
            let server_id: String = tx.query_row("SELECT value FROM meta WHERE key='server_id'", [], |r| r.get(0))?;

            // Existing record with the same key?
            let existing_id: Option<String> = tx
                .query_row("SELECT id FROM devices WHERE public_key=?1", params![public_key], |r| r.get(0))
                .optional()?;
            if let Some(id) = existing_id.as_deref() {
                let dev = Self::device_by_id(&tx, id)?.unwrap();
                match dev.status.as_str() {
                    "active" => {
                        tx.commit()?;
                        return Ok((
                            json!({"status": "active", "role": dev.role, "deviceId": dev.id, "serverId": server_id}),
                            false,
                        ));
                    }
                    "revoked" => {
                        return Err(ControlError::forbidden("device_revoked", "该设备已被撤销"));
                    }
                    "pending" => {
                        // fallthrough to create a fresh pending request for this device
                    }
                    _ => {
                        // expired / rejected: allow re-application as a fresh pending device
                    }
                }
            }

            let claim: (String, Option<i64>, Option<String>) = tx.query_row(
                "SELECT status, opened_at, claim_token_hash FROM claim_state WHERE id=1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )?;
            let (claim_status, window_opened_at, code_hash) = claim;

            if claim_status == "unclaimed" {
                let window_open = window_opened_at.is_some();
                let code_valid = match (&supplied_code, &code_hash) {
                    (Some(c), Some(h)) => sha256_hex_bytes(c.as_bytes()) == *h,
                    _ => false,
                };
                if let Some(_) = &supplied_code {
                    if !code_valid {
                        return Err(ControlError::new(StatusCode::UNAUTHORIZED, "claim_code_invalid", "认领码不正确"));
                    }
                } else if !window_open {
                    return Err(ControlError::new(StatusCode::FORBIDDEN, "claim_closed", "认领窗口已关闭，请使用部署时生成的一次性导入串"));
                }
                let device_id = existing_id.unwrap_or_else(|| Uuid::new_v4().to_string());
                if Self::device_by_id(&tx, &device_id)?.is_some() {
                    tx.execute(
                        "UPDATE devices SET name=?1, platform=?2, public_key=?3, role='owner', status='active',
                         approved_at=?4, approved_by=NULL, revoked_at=NULL WHERE id=?5",
                        params![name, platform, public_key, now, device_id],
                    )?;
                    tx.execute("UPDATE device_requests SET status='expired' WHERE device_id=?1 AND status='pending'", params![device_id])?;
                } else {
                    tx.execute(
                        "INSERT INTO devices(id, name, platform, public_key, role, status, created_at, approved_at, approved_by, revoked_at)
                         VALUES(?1, ?2, ?3, ?4, 'owner', 'active', ?5, ?5, NULL, NULL)",
                        params![device_id, name, platform, public_key, now],
                    )?;
                }
                tx.execute(
                    "UPDATE claim_state SET status='claimed', closed_at=?1, claimed_by=?2 WHERE id=1 AND status='unclaimed'",
                    params![now, device_id],
                )?;
                Self::audit(&tx, Some(&device_id), "claim", "first device claimed ownership")?;
                tx.commit()?;
                drop(conn);
                self.finish_reclaim_file();
                events.push(("device.changed", json!({"type": "device.changed", "deviceId": device_id, "status": "active", "role": "owner"})));
                return Ok((json!({"status": "active", "role": "owner", "deviceId": device_id, "serverId": server_id}), true));
            }

            // Already claimed: create pending request.
            let device_id = existing_id.unwrap_or_else(|| Uuid::new_v4().to_string());
            if Self::device_by_id(&tx, &device_id)?.is_some() {
                tx.execute(
                    "UPDATE devices SET name=?1, platform=?2, public_key=?3, role='owner', status='pending', revoked_at=NULL WHERE id=?4",
                    params![name, platform, public_key, device_id],
                )?;
            } else {
                tx.execute(
                    "INSERT INTO devices(id, name, platform, public_key, role, status, created_at)
                     VALUES(?1, ?2, ?3, ?4, 'owner', 'pending', ?5)",
                    params![device_id, name, platform, public_key, now],
                )?;
            }
            tx.execute(
                "UPDATE device_requests SET status='expired' WHERE device_id=?1 AND status='pending'",
                params![device_id],
            )?;
            let request_id = Uuid::new_v4().to_string();
            let code = random_code6();
            let expires_at = now + self.options.request_ttl.as_secs() as i64;
            tx.execute(
                "INSERT INTO device_requests(id, device_id, code, status, created_at, expires_at) VALUES(?1, ?2, ?3, 'pending', ?4, ?5)",
                params![request_id, device_id, code, now, expires_at],
            )?;
            Self::audit(&tx, None, "device_request", &format!("device={device_id}"))?;
            tx.commit()?;
            events.push((
                "device.request",
                json!({
                    "type": "device.request",
                    "requestId": request_id,
                    "deviceId": device_id,
                    "name": name,
                    "platform": platform,
                    "code": code,
                    "expiresAt": expires_at,
                }),
            ));
            Ok((
                json!({
                    "status": "pending",
                    "requestId": request_id,
                    "deviceId": device_id,
                    "verificationCode": code,
                    "expiresAt": expires_at,
                    "serverId": server_id,
                }),
                false,
            ))
        })();
        for (_, ev) in &events {
            self.push_raw(None, ev);
        }
        result.map(|(v, _)| v)
    }

    fn finish_reclaim_file(&self) {
        let _ = fs::remove_file(self.data_dir.join("claim.code"));
    }

    /// Lazily expires pending requests. Returns whether anything changed.
    fn expire_requests(tx: &Connection, now: i64) -> rusqlite::Result<()> {
        let expired: Vec<String> = {
            let mut stmt = tx.prepare("SELECT device_id FROM device_requests WHERE status='pending' AND expires_at <= ?1")?;
            let rows = stmt.query_map(params![now], |r| r.get(0))?;
            rows.filter_map(|r| r.ok()).collect()
        };
        for device_id in expired {
            tx.execute(
                "UPDATE device_requests SET status='expired' WHERE device_id=?1 AND status='pending' AND expires_at <= ?2",
                params![device_id, now],
            )?;
            tx.execute(
                "UPDATE devices SET status='expired' WHERE id=?1 AND status='pending'",
                params![device_id],
            )?;
        }
        Ok(())
    }

    pub fn request_status(&self, device_id: &str, request_id: &str) -> Result<Value, ControlError> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        Self::expire_requests(&tx, now)?;
        tx.commit()?;
        let row: Option<(String, i64, i64, Option<String>)> = conn
            .query_row(
                "SELECT status, expires_at, created_at, decided_by FROM device_requests WHERE id=?1 AND device_id=?2",
                params![request_id, device_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((status, expires_at, _, _)) = row else {
            return Err(ControlError::not_found("request_not_found", "申请不存在"));
        };
        let mut out = json!({
            "requestId": request_id,
            "status": status,
            "expiresAt": expires_at,
            "serverId": self.server_id_conn(&conn),
        });
        if let Some(dev) = Self::device_by_id(&conn, device_id)? {
            out["deviceId"] = json!(dev.id);
            if status == "approved" {
                out["role"] = json!(dev.role);
            }
        }
        Ok(out)
    }

    pub fn list_pending(&self) -> Result<Value, ControlError> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        Self::expire_requests(&tx, now_secs())?;
        let mut stmt = tx.prepare(
            "SELECT q.id, q.device_id, q.code, q.created_at, q.expires_at, d.name, d.platform, d.public_key
             FROM device_requests q JOIN devices d ON d.id = q.device_id
             WHERE q.status='pending' ORDER BY q.created_at ASC",
        )?;
        let rows = stmt.query_map([], |r| {
            Ok(json!({
                "requestId": r.get::<_, String>(0)?,
                "deviceId": r.get::<_, String>(1)?,
                "code": r.get::<_, String>(2)?,
                "createdAt": r.get::<_, i64>(3)?,
                "expiresAt": r.get::<_, i64>(4)?,
                "name": r.get::<_, String>(5)?,
                "platform": r.get::<_, String>(6)?,
                "publicKey": r.get::<_, String>(7)?,
            }))
        })?;
        let requests: Vec<Value> = rows.filter_map(|r| r.ok()).collect();
        drop(stmt);
        tx.commit()?;
        Ok(json!({"requests": requests}))
    }

    /// Approves a pending request. `approver` is the authenticated active owner.
    /// The approval signature (over the canonical approval string) must verify
    /// against an active registered owner key; the request signature already
    /// binds that owner to this call.
    pub fn approve_device(
        &self,
        approver: &DeviceRecord,
        request_id: &str,
        code: &str,
        role: &str,
        target_public_key: &str,
        approval_signature: &str,
    ) -> Result<Value, ControlError> {
        if role != "owner" {
            return Err(ControlError::bad_request("invalid_role", "仅支持批准为所有者（owner）"));
        }
        let target_key = target_public_key.trim().replace("\r\n", "\n");
        let code = code.trim();
        let server_id = self.server_id();
        let canonical = format!("rmsend-approve-v1\n{server_id}\n{request_id}\n{code}\n{target_key}");
        if !verify_signature_b64(&approver.public_key, canonical.as_bytes(), approval_signature) {
            return Err(ControlError::forbidden("invalid_approval_signature", "批准签名验证失败"));
        }

        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        Self::expire_requests(&tx, now)?;
        let row: Option<(String, String, String, String)> = tx
            .query_row(
                "SELECT q.status, q.code, q.device_id, d.public_key FROM device_requests q JOIN devices d ON d.id=q.device_id WHERE q.id=?1",
                params![request_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((status, stored_code, device_id, stored_key)) = row else {
            tx.commit()?;
            return Err(ControlError::not_found("request_not_found", "申请不存在"));
        };
        if status != "pending" {
            tx.commit()?;
            let e = ControlError::conflict("request_not_pending", format!("申请当前状态为 {status}"));
            return Err(e.with_extra(json!({"status": status})));
        }
        if stored_code != code {
            tx.commit()?;
            return Err(ControlError::forbidden("code_mismatch", "验证码不匹配"));
        }
        if stored_key.trim() != target_key {
            tx.commit()?;
            return Err(ControlError::forbidden("key_mismatch", "目标设备公钥不匹配"));
        }
        tx.execute(
            "UPDATE device_requests SET status='approved', decided_at=?1, decided_by=?2 WHERE id=?3",
            params![now, approver.id, request_id],
        )?;
        tx.execute(
            "UPDATE devices SET status='active', role='owner', approved_at=?1, approved_by=?2, revoked_at=NULL WHERE id=?3",
            params![now, approver.id, device_id],
        )?;
        Self::audit(&tx, Some(&approver.id), "device_approved", &format!("device={device_id} request={request_id}"))?;
        tx.commit()?;
        drop(conn);
        self.push_raw(
            None,
            &json!({"type": "device.changed", "deviceId": device_id, "status": "active", "role": "owner"}),
        );
        Ok(json!({"status": "approved", "deviceId": device_id, "role": "owner", "serverId": server_id}))
    }

    pub fn reject_request(&self, approver: &DeviceRecord, request_id: &str) -> Result<Value, ControlError> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        Self::expire_requests(&tx, now)?;
        let row: Option<(String, String)> = tx
            .query_row("SELECT status, device_id FROM device_requests WHERE id=?1", params![request_id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()?;
        let Some((status, device_id)) = row else {
            tx.commit()?;
            return Err(ControlError::not_found("request_not_found", "申请不存在"));
        };
        if status != "pending" {
            tx.commit()?;
            return Err(ControlError::conflict("request_not_pending", format!("申请当前状态为 {status}")));
        }
        tx.execute(
            "UPDATE device_requests SET status='rejected', decided_at=?1, decided_by=?2 WHERE id=?3",
            params![now, approver.id, request_id],
        )?;
        tx.execute(
            "UPDATE devices SET status='rejected', revoked_at=?1 WHERE id=?2 AND status='pending'",
            params![now, device_id],
        )?;
        Self::audit(&tx, Some(&approver.id), "device_rejected", &format!("device={device_id}"))?;
        tx.commit()?;
        drop(conn);
        self.push_raw(None, &json!({"type": "device.changed", "deviceId": device_id, "status": "rejected"}));
        Ok(json!({"status": "rejected", "deviceId": device_id}))
    }

    pub fn list_devices(&self) -> Result<Value, ControlError> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        Self::expire_requests(&tx, now_secs())?;
        let mut stmt = tx.prepare(
            "SELECT id, name, platform, public_key, role, status, created_at, approved_at, approved_by, revoked_at
             FROM devices ORDER BY created_at ASC",
        )?;
        let rows = stmt.query_map([], row_to_device)?;
        let mut out = Vec::new();
        for dev in rows.flatten() {
            let mut v = dev.to_public_json();
            v["publicKey"] = json!(dev.public_key);
            out.push(v);
        }
        drop(stmt);
        tx.commit()?;
        Ok(json!({"devices": out}))
    }

    pub fn revoke_device(&self, actor: &DeviceRecord, target_id: &str) -> Result<Value, ControlError> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        let Some(target) = Self::device_by_id(&tx, target_id)? else {
            tx.commit()?;
            return Err(ControlError::not_found("device_not_found", "设备不存在"));
        };
        if target.status != "active" {
            tx.commit()?;
            return Err(ControlError::conflict("device_not_active", "设备当前不是已激活状态"));
        }
        if target.role == "owner" {
            let owners: i64 = tx.query_row(
                "SELECT COUNT(*) FROM devices WHERE role='owner' AND status='active'",
                [],
                |r| r.get(0),
            )?;
            if owners <= 1 {
                tx.commit()?;
                return Err(ControlError::conflict("last_owner", "不能撤销最后一台所有者设备"));
            }
        }
        tx.execute(
            "UPDATE devices SET status='revoked', revoked_at=?1 WHERE id=?2",
            params![now, target_id],
        )?;
        tx.execute(
            "UPDATE device_requests SET status='expired' WHERE device_id=?1 AND status='pending'",
            params![target_id],
        )?;
        Self::audit(&tx, Some(&actor.id), "device_revoked", &format!("device={target_id}"))?;
        tx.commit()?;
        drop(conn);
        self.push_raw(None, &json!({"type": "device.revoked", "deviceId": target_id}));
        self.close_subscribers(target_id);
        Ok(json!({"status": "revoked", "deviceId": target_id}))
    }

    // ---- channels ---------------------------------------------------------

    fn channel_json(&self, conn: &Connection, channel_id: &str, deleted: Option<i64>) -> rusqlite::Result<Option<Value>> {
        let row: Option<(String, String, i64, i64, Option<i64>, i64, i64, Option<String>)> = conn
            .query_row(
                "SELECT name, password_ct, key_version, revision, deleted_at, created_at, updated_at, updated_by_device
                 FROM channels WHERE channel_id=?1",
                params![channel_id],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                    ))
                },
            )
            .optional()?;
        let _ = deleted;
        let Some((name, password_ct, key_version, revision, deleted_at, created_at, updated_at, updated_by)) = row else {
            return Ok(None);
        };
        let password = if deleted_at.is_none() { self.decrypt_password(&password_ct).unwrap_or_default() } else { String::new() };
        Ok(Some(json!({
            "channelId": channel_id,
            "name": name,
            "password": password,
            "keyVersion": key_version,
            "revision": revision,
            "deletedAt": deleted_at,
            "createdAt": created_at,
            "updatedAt": updated_at,
            "updatedByDevice": updated_by,
        })))
    }

    fn add_event(conn: &Connection, revision: i64, op: &str, channel_id: Option<&str>, payload: &Value) -> rusqlite::Result<()> {
        conn.execute(
            "INSERT INTO channel_events(revision, op, channel_id, payload_json, created_at) VALUES(?1, ?2, ?3, ?4, ?5)",
            params![revision, op, channel_id, payload.to_string(), now_secs()],
        )?;
        Ok(())
    }

    fn bump_revision(conn: &Connection) -> rusqlite::Result<i64> {
        let current: i64 = conn
            .query_row("SELECT value FROM meta WHERE key='config_revision'", [], |r| {
                Ok(r.get::<_, String>(0)?.parse().unwrap_or(0))
            })
            .unwrap_or(0);
        let next = current + 1;
        conn.execute(
            "INSERT INTO meta(key, value) VALUES('config_revision', ?1)
             ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            params![next.to_string()],
        )?;
        Ok(next)
    }

    fn decrypt_event(&self, op: &str, payload_json: &str) -> Value {
        let mut payload: Value = serde_json::from_str(payload_json).unwrap_or_else(|_| json!({}));
        if matches!(op, "channel.created" | "channel.updated") {
            if let Some(ct) = payload.get("passwordCt").and_then(|v| v.as_str()).map(str::to_string) {
                payload["password"] = json!(self.decrypt_password(&ct).unwrap_or_default());
                if let Some(obj) = payload.as_object_mut() {
                    obj.remove("passwordCt");
                }
            }
        }
        payload
    }

    /// Full snapshot. Only active (non-deleted) channels are included in
    /// `channels`, along with all tombstones ever recorded.
    pub fn sync_snapshot(&self) -> Result<Value, ControlError> {
        let conn = self.db.lock().unwrap();
        let revision = self.revision_conn(&conn);
        let mut stmt = conn.prepare("SELECT channel_id FROM channels WHERE deleted_at IS NULL ORDER BY created_at ASC")?;
        let ids: Vec<String> = stmt.query_map([], |r| r.get(0))?.filter_map(|r| r.ok()).collect();
        drop(stmt);
        let mut channels = Vec::new();
        for id in ids {
            if let Some(mut ch) = self.channel_json(&conn, &id, None)? {
                ch["invites"] = self.channel_invites(&conn, &id);
                channels.push(ch);
            }
        }
        let tombstones: Vec<Value> = {
            let mut stmt = conn.prepare("SELECT channel_id, name, deleted_at, revision FROM channels WHERE deleted_at IS NOT NULL ORDER BY deleted_at ASC")?;
            let rows = stmt.query_map([], |r| {
                Ok(json!({"channelId": r.get::<_, String>(0)?, "name": r.get::<_, String>(1)?, "deletedAt": r.get::<_, Option<i64>>(2)?, "revision": r.get::<_, i64>(3)?}))
            })?;
            rows.filter_map(|r| r.ok()).collect()
        };
        let entry = self.entry_url_conn(&conn);
        let ws = entry.as_deref().and_then(ws_url_from_entry);
        Ok(json!({
            "serverId": self.server_id_conn(&conn),
            "revision": revision,
            "since": 0,
            "reset": true,
            "entryUrl": entry,
            "wsUrl": ws,
            "capabilities": self.capabilities(),
            "channels": channels,
            "tombstones": tombstones,
            "events": [],
        }))
    }

    fn channel_invites(&self, conn: &Connection, channel_id: &str) -> Value {
        let Ok(mut stmt) = conn.prepare(
            "SELECT id, created_at, expires_at, revoked_at FROM channel_members WHERE channel_id=?1 AND role='guest' ORDER BY created_at ASC",
        ) else {
            return json!([]);
        };
        let rows = stmt.query_map(params![channel_id], |r| {
            Ok(json!({
                "inviteId": r.get::<_, i64>(0)?,
                "createdAt": r.get::<_, i64>(1)?,
                "expiresAt": r.get::<_, Option<i64>>(2)?,
                "revokedAt": r.get::<_, Option<i64>>(3)?,
            }))
        });
        match rows {
            Ok(rows) => json!(rows.filter_map(|r| r.ok()).collect::<Vec<_>>()),
            Err(_) => json!([]),
        }
    }

    /// Incremental sync for `since > 0`. Returns None when `since` is ahead of
    /// the server revision (client must do a full reset).
    pub fn sync_since(&self, since: i64) -> Result<Option<Value>, ControlError> {
        let conn = self.db.lock().unwrap();
        let revision = self.revision_conn(&conn);
        if since > revision {
            return Ok(None);
        }
        let mut stmt = conn.prepare(
            "SELECT seq, revision, op, channel_id, payload_json FROM channel_events WHERE revision > ?1 ORDER BY seq ASC",
        )?;
        let rows = stmt.query_map(params![since], |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, Option<String>>(3)?,
                r.get::<_, String>(4)?,
            ))
        })?;
        let mut events = Vec::new();
        for row in rows {
            let (seq, rev, op, channel_id, payload_json) = row?;
            events.push(json!({
                "seq": seq,
                "revision": rev,
                "op": op,
                "channelId": channel_id,
                "payload": self.decrypt_event(&op, &payload_json),
            }));
        }
        let entry = self.entry_url_conn(&conn);
        let ws = entry.as_deref().and_then(ws_url_from_entry);
        Ok(Some(json!({
            "serverId": self.server_id_conn(&conn),
            "revision": revision,
            "since": since,
            "reset": false,
            "entryUrl": entry,
            "wsUrl": ws,
            "capabilities": self.capabilities(),
            "events": events,
        })))
    }

    pub fn create_channel(
        &self,
        actor: &DeviceRecord,
        name: Option<&str>,
        channel_id: Option<&str>,
        password: Option<&str>,
    ) -> Result<(Value, i64), ControlError> {
        let channel_id = match channel_id {
            Some(raw) => {
                let raw = raw.trim();
                if raw.is_empty() || raw.len() > 64 || !raw.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
                    return Err(ControlError::bad_request("invalid_channel_id", "频道 ID 只能包含字母、数字、下划线和连字符，长度 1-64"));
                }
                raw.to_string()
            }
            None => random_channel_id(),
        };
        let name: String = {
            let n = name.map(str::trim).filter(|s| !s.is_empty()).unwrap_or(channel_id.as_str());
            n.chars().take(64).collect()
        };
        let password: String = match password.map(str::trim).filter(|p| !p.is_empty()) {
            Some(p) => p.chars().take(256).collect(),
            None => random_password(),
        };

        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        let existing_rev: Option<i64> = tx
            .query_row("SELECT revision FROM channels WHERE channel_id=?1", params![channel_id], |r| r.get(0))
            .optional()?;
        if let Some(rev) = existing_rev {
            let current = self.channel_json(&tx, &channel_id, None)?;
            let deleted: bool = current.as_ref().and_then(|c| c["deletedAt"].as_i64()).is_some();
            tx.commit()?;
            let mut err = ControlError::conflict(if deleted { "channel_tombstoned" } else { "channel_exists" }, "频道 ID 已存在");
            err.extra = Some(json!({"channelId": channel_id, "currentRevision": rev, "deleted": deleted, "channel": current}));
            return Err(err);
        }
        let revision = Self::bump_revision(&tx)?;
        let password_ct = self.encrypt_password(&password)?;
        tx.execute(
            "INSERT INTO channels(channel_id, name, password_ct, key_version, revision, deleted_at, created_at, updated_at, updated_by_device)
             VALUES(?1, ?2, ?3, 1, ?4, NULL, ?5, ?5, ?6)",
            params![channel_id, name, password_ct, revision, now, actor.id],
        )?;
        Self::add_event(
            &tx,
            revision,
            "channel.created",
            Some(&channel_id),
            &json!({"channelId": channel_id, "name": name, "passwordCt": password_ct, "keyVersion": 1, "revision": revision, "createdAt": now, "updatedAt": now}),
        )?;
        Self::audit(&tx, Some(&actor.id), "channel_created", &format!("channel={channel_id}"))?;
        let ch = self.channel_json(&tx, &channel_id, None)?;
        tx.commit()?;
        drop(conn);
        self.push_config_changed(revision);
        Ok((ch.unwrap_or(Value::Null), revision))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_channel(
        &self,
        actor: &DeviceRecord,
        channel_id: &str,
        if_match: Option<i64>,
        name: Option<&str>,
        password: Option<&str>,
        rotate: bool,
    ) -> Result<Value, ControlError> {
        let Some(if_match) = if_match else {
            return Err(ControlError::new(StatusCode::PRECONDITION_REQUIRED, "if_match_required", "修改频道必须携带 If-Match: <revision>"));
        };
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        let current = self.channel_json(&tx, channel_id, None)?;
        let Some(current) = current else {
            tx.commit()?;
            return Err(ControlError::not_found("channel_not_found", "频道不存在"));
        };
        if current["deletedAt"].is_i64() {
            tx.commit()?;
            return Err(ControlError::not_found("channel_not_found", "频道不存在"));
        }
        let current_rev = current["revision"].as_i64().unwrap_or(0);
        if current_rev != if_match {
            let server_rev = self.revision_conn(&tx);
            tx.commit()?;
            let mut err = ControlError::conflict("conflict", "频道已被其他设备修改");
            err.extra = Some(json!({"currentRevision": current_rev, "channel": current, "serverRevision": server_rev}));
            return Err(err);
        }
        let old_name = current["name"].as_str().unwrap_or("").to_string();
        let old_password = current["password"].as_str().unwrap_or("").to_string();
        let new_name: String = match name.map(str::trim).filter(|s| !s.is_empty()) {
            Some(n) => n.chars().take(64).collect(),
            None => old_name.clone(),
        };
        let requested_password = password.map(str::trim).filter(|p| !p.is_empty()).map(|p| p.chars().take(256).collect::<String>());
        let new_password: String = if rotate {
            match requested_password {
                Some(p) => p,
                None => random_password(),
            }
        } else {
            match requested_password {
                Some(p) => p,
                None => old_password.clone(),
            }
        };
        let name_changed = new_name != old_name && name.map(|s| !s.trim().is_empty()).unwrap_or(false);
        let password_changed = new_password != old_password;
        if !name_changed && !password_changed {
            let rev = self.revision_conn(&tx);
            tx.commit()?;
            return Ok(json!({"channel": current, "revision": rev, "changed": false}));
        }
        let old_key_version = current["keyVersion"].as_i64().unwrap_or(1);
        let new_key_version = if password_changed { old_key_version + 1 } else { old_key_version };
        let revision = Self::bump_revision(&tx)?;
        let password_ct = self.encrypt_password(&new_password)?;
        tx.execute(
            "UPDATE channels SET name=?1, password_ct=?2, key_version=?3, revision=?4, updated_at=?5, updated_by_device=?6 WHERE channel_id=?7",
            params![new_name, password_ct, new_key_version, revision, now, actor.id, channel_id],
        )?;
        Self::add_event(
            &tx,
            revision,
            "channel.updated",
            Some(channel_id),
            &json!({
                "channelId": channel_id,
                "name": new_name,
                "passwordCt": password_ct,
                "keyVersion": new_key_version,
                "revision": revision,
                "createdAt": current["createdAt"],
                "updatedAt": now,
                "passwordChanged": password_changed,
            }),
        )?;
        Self::audit(
            &tx,
            Some(&actor.id),
            "channel_updated",
            &format!("channel={channel_id} name_changed={name_changed} password_changed={password_changed}"),
        )?;
        let updated = self.channel_json(&tx, channel_id, None)?.unwrap_or(Value::Null);
        tx.commit()?;
        drop(conn);
        if password_changed {
            let _ = self.password_changed_tx.send(channel_id.to_string());
        }
        self.push_config_changed(revision);
        Ok(json!({"channel": updated, "revision": revision, "changed": true}))
    }

    pub fn delete_channel(
        &self,
        actor: &DeviceRecord,
        channel_id: &str,
        if_match: Option<i64>,
    ) -> Result<Value, ControlError> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        let current = self.channel_json(&tx, channel_id, None)?;
        let Some(current) = current else {
            tx.commit()?;
            return Err(ControlError::not_found("channel_not_found", "频道不存在"));
        };
        if current["deletedAt"].is_i64() {
            tx.commit()?;
            return Err(ControlError::not_found("channel_not_found", "频道不存在"));
        }
        let current_rev = current["revision"].as_i64().unwrap_or(0);
        if let Some(expected) = if_match {
            if expected != current_rev {
                tx.commit()?;
                let mut err = ControlError::conflict("conflict", "频道已被其他设备修改");
                err.extra = Some(json!({"currentRevision": current_rev, "channel": current}));
                return Err(err);
            }
        }
        let revision = Self::bump_revision(&tx)?;
        tx.execute(
            "UPDATE channels SET deleted_at=?1, revision=?2, updated_at=?3, updated_by_device=?4 WHERE channel_id=?5",
            params![now, revision, now, actor.id, channel_id],
        )?;
        Self::add_event(
            &tx,
            revision,
            "channel.deleted",
            Some(channel_id),
            &json!({"channelId": channel_id, "name": current["name"], "keyVersion": current["keyVersion"], "deletedAt": now, "revision": revision}),
        )?;
        tx.execute(
            "UPDATE channel_members SET revoked_at=?1 WHERE channel_id=?2 AND revoked_at IS NULL",
            params![now, channel_id],
        )?;
        Self::audit(&tx, Some(&actor.id), "channel_deleted", &format!("channel={channel_id}"))?;
        tx.commit()?;
        drop(conn);
        self.push_config_changed(revision);
        Ok(json!({"channelId": channel_id, "deletedAt": now, "revision": revision}))
    }

    // ---- guest invites ----------------------------------------------------

    pub fn create_invite(&self, actor: &DeviceRecord, channel_id: &str, expires_in_secs: Option<i64>) -> Result<Value, ControlError> {
        let conn = self.db.lock().unwrap();
        let active: Option<Option<i64>> = conn
            .query_row("SELECT deleted_at FROM channels WHERE channel_id=?1", params![channel_id], |r| r.get(0))
            .optional()?;
        match active {
            Some(None) => {}
            _ => return Err(ControlError::not_found("channel_not_found", "频道不存在")),
        }
        let now = now_secs();
        let expires_at = expires_in_secs.filter(|s| *s > 0).map(|s| now + s.min(366 * 86_400));
        let ticket = random_ticket();
        let hash = sha256_hex_bytes(ticket.as_bytes());
        conn.execute(
            "INSERT INTO channel_members(channel_id, guest_device_id, ticket_hash, role, created_at, revoked_at, expires_at)
             VALUES(?1, NULL, ?2, 'guest', ?3, NULL, ?4)",
            params![channel_id, hash, now, expires_at],
        )?;
        let invite_id = conn.last_insert_rowid();
        Self::audit(&conn, Some(&actor.id), "invite_created", &format!("channel={channel_id} invite={invite_id}"))?;
        Ok(json!({"inviteId": invite_id, "channelId": channel_id, "ticket": ticket, "createdAt": now, "expiresAt": expires_at}))
    }

    pub fn revoke_invite(&self, actor: &DeviceRecord, channel_id: &str, invite_id: i64) -> Result<Value, ControlError> {
        let conn = self.db.lock().unwrap();
        let changed = conn.execute(
            "UPDATE channel_members SET revoked_at=?1 WHERE id=?2 AND channel_id=?3 AND role='guest' AND revoked_at IS NULL",
            params![now_secs(), invite_id, channel_id],
        )?;
        if changed == 0 {
            return Err(ControlError::not_found("invite_not_found", "访客票据不存在或已撤销"));
        }
        Self::audit(&conn, Some(&actor.id), "invite_revoked", &format!("channel={channel_id} invite={invite_id}"))?;
        Ok(json!({"inviteId": invite_id, "channelId": channel_id, "revoked": true}))
    }

    // ---- operator actions (local CLI / env only, never HTTP) --------------

    pub fn reopen_claim(&self, source: &str) -> anyhow::Result<String> {
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        let code = random_code6();
        let hash = sha256_hex_bytes(code.as_bytes());
        tx.execute(
            "UPDATE claim_state SET status='unclaimed', opened_at=?1, closed_at=NULL, claimed_by=NULL, claim_token_hash=?2 WHERE id=1",
            params![now, hash],
        )?;
        let revoked = tx.execute(
            "UPDATE devices SET status='revoked', revoked_at=?1 WHERE status='active'",
            params![now],
        )?;
        tx.execute("UPDATE device_requests SET status='expired' WHERE status='pending'", [])?;
        tx.execute("DELETE FROM nonces", [])?;
        Self::audit(&tx, Some("local-cli"), "reopen_claim", &format!("source={source} revoked_devices={revoked}"))?;
        tx.commit()?;
        drop(conn);
        write_private_file(&self.data_dir.join("claim.code"), &format!("{code}\n"))?;
        self.push_config_changed(self.current_revision());
        Ok(code)
    }

    pub fn close_claim_window(&self) -> anyhow::Result<()> {
        let conn = self.db.lock().unwrap();
        conn.execute("UPDATE claim_state SET opened_at=NULL WHERE id=1 AND status='unclaimed'", [])?;
        let _ = fs::remove_file(self.data_dir.join("claim.code"));
        Ok(())
    }

    pub fn set_entry_url_local(&self, url: &str, source: &str) -> anyhow::Result<i64> {
        let normalized = normalize_entry_url(url)?;
        let mut conn = self.db.lock().unwrap();
        let tx = conn.transaction()?;
        let now = now_secs();
        tx.execute(
            "INSERT INTO address_candidates(url, added_at, source) VALUES(?1, ?2, ?3)
             ON CONFLICT(url) DO UPDATE SET added_at=excluded.added_at, source=excluded.source",
            params![normalized, now, source],
        )?;
        tx.execute(
            "INSERT INTO meta(key, value) VALUES('active_entry_url', ?1)
             ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            params![normalized],
        )?;
        let revision = Self::bump_revision(&tx)?;
        Self::add_event(
            &tx,
            revision,
            "server.entry",
            None,
            &json!({"entryUrl": normalized, "wsUrl": ws_url_from_entry(&normalized), "updatedAt": now}),
        )?;
        Self::audit(&tx, Some("local-cli"), "set_entry_url", &format!("url={normalized}"))?;
        tx.commit()?;
        drop(conn);
        self.push_config_changed(revision);
        Ok(revision)
    }

    pub fn read_claim_code(&self) -> Option<String> {
        if self.claim_public_state() != "open" {
            return None;
        }
        fs::read_to_string(self.data_dir.join("claim.code")).ok().map(|s| s.trim().to_string())
    }

    #[cfg(test)]
    pub fn audit_entries(&self) -> Vec<String> {
        let conn = self.db.lock().unwrap();
        let mut stmt = conn.prepare("SELECT action FROM audit_log ORDER BY id ASC").unwrap();
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).unwrap();
        rows.filter_map(|r| r.ok()).collect()
    }
}

fn row_to_device(r: &rusqlite::Row<'_>) -> rusqlite::Result<DeviceRecord> {
    Ok(DeviceRecord {
        id: r.get(0)?,
        name: r.get(1)?,
        platform: r.get(2)?,
        public_key: r.get(3)?,
        role: r.get(4)?,
        status: r.get(5)?,
        created_at: r.get(6)?,
        approved_at: r.get(7)?,
        approved_by: r.get(8)?,
        revoked_at: r.get(9)?,
    })
}

/// Verifies a base64url (no padding) Ed25519 signature against an SPKI PEM key.
pub fn verify_signature_b64(public_key_pem: &str, message: &[u8], signature_b64: &str) -> bool {
    use ed25519_dalek::Verifier;
    let Ok(key) = VerifyingKey::from_public_key_pem(public_key_pem.trim()) else {
        return false;
    };
    let Ok(sig_bytes) = URL_SAFE_NO_PAD.decode(signature_b64.trim()) else {
        return false;
    };
    let Ok(sig) = ed25519_dalek::Signature::from_slice(&sig_bytes) else {
        return false;
    };
    key.verify(message, &sig).is_ok()
}

pub fn normalize_entry_url(raw: &str) -> anyhow::Result<String> {
    let trimmed = raw.trim().trim_end_matches('/');
    let Some(rest) = trimmed.strip_prefix("https://").or_else(|| trimmed.strip_prefix("http://")) else {
        anyhow::bail!("入口地址必须以 https:// 开头");
    };
    if rest.is_empty() || rest.contains(char::is_whitespace) {
        anyhow::bail!("入口地址格式无效");
    }
    Ok(trimmed.to_string())
}

pub fn ws_url_from_entry(entry: &str) -> Option<String> {
    let trimmed = entry.trim().trim_end_matches('/');
    let ws = if let Some(rest) = trimmed.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("ws://{rest}")
    } else if trimmed.starts_with("wss://") || trimmed.starts_with("ws://") {
        trimmed.to_string()
    } else {
        return None;
    };
    Some(format!("{ws}/rmsend/v1/ws"))
}

pub fn parse_master_key_hex(raw: &str) -> anyhow::Result<[u8; 32]> {
    let cleaned = raw.trim();
    if cleaned.len() != 64 {
        anyhow::bail!("RMSEND_MASTER_KEY must be 64 hex characters (32 bytes)");
    }
    let mut out = [0u8; 32];
    for i in 0..32 {
        out[i] = u8::from_str_radix(&cleaned[i * 2..i * 2 + 2], 16)?;
    }
    Ok(out)
}

/// Loads the master key from `RMSEND_MASTER_KEY`, or falls back to a 0600
/// key file inside `data_dir` (created on first use).
pub fn load_or_create_master_key(data_dir: &Path) -> anyhow::Result<[u8; 32]> {
    if let Ok(raw) = std::env::var("RMSEND_MASTER_KEY") {
        if !raw.trim().is_empty() {
            return parse_master_key_hex(&raw);
        }
    }
    let path = data_dir.join("master_key");
    if let Ok(existing) = fs::read_to_string(&path) {
        if let Ok(key) = parse_master_key_hex(&existing) {
            return Ok(key);
        }
        anyhow::bail!("master_key file is corrupted (expected 64 hex characters)");
    }
    let key_bytes = random_bytes(32);
    let hex: String = key_bytes.iter().map(|b| format!("{b:02x}")).collect();
    write_private_file(&path, &format!("{hex}\n"))?;
    let arr: [u8; 32] = key_bytes.try_into().unwrap();
    Ok(arr)
}

#[cfg(unix)]
pub fn write_private_file(path: &Path, content: &str) -> anyhow::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = fs::OpenOptions::new().create(true).write(true).truncate(true).mode(0o600).open(path)?;
    f.write_all(content.as_bytes())?;
    Ok(())
}

#[cfg(not(unix))]
pub fn write_private_file(path: &Path, content: &str) -> anyhow::Result<()> {
    use std::io::Write;
    let mut f = fs::OpenOptions::new().create(true).write(true).truncate(true).open(path)?;
    f.write_all(content.as_bytes())?;
    Ok(())
}

/// Creates a timestamped `VACUUM INTO` backup of the control database and
/// prunes older backups beyond `keep`.
pub fn backup_database(data_dir: &Path, db_path: &Path, keep: usize) -> anyhow::Result<PathBuf> {
    let backup_dir = data_dir.join("backups");
    fs::create_dir_all(&backup_dir)?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let ts = format_timestamp_utc(now as i64);
    let mut target = backup_dir.join(format!("control-{ts}.db"));
    let mut n = 1;
    while target.exists() {
        target = backup_dir.join(format!("control-{ts}-{n}.db"));
        n += 1;
    }
    let conn = Connection::open(db_path)?;
    conn.execute("VACUUM INTO ?1", params![target.to_string_lossy().to_string()])?;
    drop(conn);
    // Prune oldest beyond `keep`.
    if keep > 0 {
        let mut backups: Vec<PathBuf> = fs::read_dir(&backup_dir)?
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.file_name().map(|n| n.to_string_lossy().starts_with("control-") && n.to_string_lossy().ends_with(".db")).unwrap_or(false))
            .collect();
        backups.sort();
        while backups.len() > keep {
            let oldest = backups.remove(0);
            let _ = fs::remove_file(oldest);
        }
    }
    Ok(target)
}

fn format_timestamp_utc(secs: i64) -> String {
    // Civil date from unix seconds (days since 1970-01-01, Howard Hinnant).
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let (h, m, s) = (rem / 3600, (rem % 3600) / 60, rem % 60);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let mth = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if mth <= 2 { y + 1 } else { y };
    format!("{y:04}{mth:02}{d:02}-{h:02}{m:02}{s:02}")
}

const SCHEMA_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS claim_state(
  id INTEGER PRIMARY KEY CHECK(id=1),
  status TEXT NOT NULL,
  opened_at INTEGER,
  closed_at INTEGER,
  claimed_by TEXT,
  claim_token_hash TEXT
);
CREATE TABLE IF NOT EXISTS devices(
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  platform TEXT NOT NULL,
  public_key TEXT NOT NULL,
  role TEXT NOT NULL DEFAULT 'owner',
  status TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  approved_at INTEGER,
  approved_by TEXT,
  revoked_at INTEGER
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_devices_public_key ON devices(public_key);
CREATE TABLE IF NOT EXISTS device_requests(
  id TEXT PRIMARY KEY,
  device_id TEXT NOT NULL,
  code TEXT NOT NULL,
  status TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  decided_at INTEGER,
  decided_by TEXT
);
CREATE TABLE IF NOT EXISTS channels(
  channel_id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  password_ct TEXT NOT NULL,
  key_version INTEGER NOT NULL DEFAULT 1,
  revision INTEGER NOT NULL,
  deleted_at INTEGER,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  updated_by_device TEXT
);
CREATE TABLE IF NOT EXISTS channel_members(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  channel_id TEXT NOT NULL,
  guest_device_id TEXT,
  ticket_hash TEXT,
  role TEXT NOT NULL DEFAULT 'guest',
  created_at INTEGER NOT NULL,
  revoked_at INTEGER,
  expires_at INTEGER
);
CREATE TABLE IF NOT EXISTS channel_events(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  revision INTEGER NOT NULL,
  op TEXT NOT NULL,
  channel_id TEXT,
  payload_json TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS address_candidates(
  url TEXT PRIMARY KEY,
  added_at INTEGER NOT NULL,
  source TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS nonces(
  nonce TEXT PRIMARY KEY,
  device_id TEXT,
  expires_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS audit_log(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  at INTEGER NOT NULL,
  actor TEXT,
  action TEXT NOT NULL,
  detail TEXT
);
"#;

/// Reads `RMSEND_CONTROL_PLANE_ENABLED` (default true).
pub fn control_plane_enabled_from_env() -> bool {
    match std::env::var("RMSEND_CONTROL_PLANE_ENABLED") {
        Ok(raw) => !matches!(raw.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no" | "off"),
        Err(_) => true,
    }
}

pub fn data_dir_from_env() -> PathBuf {
    std::env::var("RMSEND_DATA_DIR").ok().filter(|s| !s.trim().is_empty()).map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/var/lib/rmsend"))
}

pub fn probe_ports_from_env() -> Vec<u16> {
    std::env::var("RMSEND_PROBE_PORTS")
        .ok()
        .map(|raw| raw.split(',').filter_map(|p| p.trim().parse::<u16>().ok()).collect::<Vec<_>>())
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| vec![3443, 443])
}

/// Converts a ControlError into AppError for non-control modules if needed.
#[allow(dead_code)]
pub fn control_error_to_app_error(err: ControlError) -> AppError {
    AppError::status(err.status, Some(err.message))
}
