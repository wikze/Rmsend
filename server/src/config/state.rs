use crate::util::proxy::TrustedProxies;
use axum::body::Bytes;
use localsend::webrtc::signaling::{
    ClientInfoWithoutId, WsServerMessage, WsServerRelayTextMessage,
};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, Mutex, RwLock};
use uuid::Uuid;

/// Runtime configuration loaded from environment variables.
#[derive(Clone, Debug)]
pub struct ServerConfig {
    pub max_connections_per_ip: usize,
    pub max_peers_per_channel: usize,
    pub max_channels: usize,
    pub max_requests_per_ip_per_hour: u32,
    pub max_messages_per_ip_per_hour: u32,
    pub max_text_payload_bytes: usize,
    pub max_relay_file_bytes: usize,
    pub max_offline_messages_per_channel: usize,
    pub offline_message_ttl: Duration,
    pub channel_idle_ttl: Duration,
    pub require_channel_password: bool,
    pub server_access_token: Option<String>,
}

impl Default for ServerConfig {
    fn default() -> Self {
        Self {
            max_connections_per_ip: 10,
            max_peers_per_channel: 20,
            max_channels: 1000,
            max_requests_per_ip_per_hour: 1000,
            max_messages_per_ip_per_hour: 10_000,
            max_text_payload_bytes: 65_536,
            max_relay_file_bytes: 50 * 1024 * 1024,
            max_offline_messages_per_channel: 30,
            offline_message_ttl: Duration::from_secs(86_400),
            channel_idle_ttl: Duration::from_secs(86_400),
            require_channel_password: false,
            server_access_token: None,
        }
    }
}

impl ServerConfig {
    pub fn from_env() -> Self {
        let default = Self::default();
        Self {
            max_connections_per_ip: parse_env("MAX_CONNECTIONS_PER_IP", default.max_connections_per_ip),
            max_peers_per_channel: parse_env("MAX_PEERS_PER_CHANNEL", default.max_peers_per_channel),
            max_channels: parse_env("MAX_CHANNELS", default.max_channels),
            max_requests_per_ip_per_hour: parse_env(
                "MAX_REQUESTS_PER_IP_PER_HOUR",
                default.max_requests_per_ip_per_hour,
            ),
            max_messages_per_ip_per_hour: parse_env(
                "MAX_MESSAGES_PER_IP_PER_HOUR",
                default.max_messages_per_ip_per_hour,
            ),
            max_text_payload_bytes: parse_env("MAX_TEXT_PAYLOAD_BYTES", default.max_text_payload_bytes),
            max_relay_file_bytes: parse_env("MAX_RELAY_FILE_BYTES", default.max_relay_file_bytes),
            max_offline_messages_per_channel: parse_env(
                "MAX_OFFLINE_MESSAGES_PER_CHANNEL",
                default.max_offline_messages_per_channel,
            ),
            offline_message_ttl: Duration::from_secs(parse_env(
                "OFFLINE_MESSAGE_TTL_SECS",
                default.offline_message_ttl.as_secs(),
            )),
            channel_idle_ttl: Duration::from_secs(parse_env(
                "CHANNEL_IDLE_TTL_SECS",
                default.channel_idle_ttl.as_secs(),
            )),
            require_channel_password: parse_bool_env(
                "REQUIRE_CHANNEL_PASSWORD",
                default.require_channel_password,
            ),
            server_access_token: std::env::var("SERVER_ACCESS_TOKEN")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
        }
    }
}

fn parse_env<T: std::str::FromStr>(key: &str, default: T) -> T
where
    T::Err: std::fmt::Display,
{
    match std::env::var(key) {
        Ok(raw) if !raw.trim().is_empty() => raw
            .trim()
            .parse::<T>()
            .unwrap_or_else(|e| panic!("Invalid {key} value '{raw}': {e}")),
        _ => default,
    }
}

fn parse_bool_env(key: &str, default: bool) -> bool {
    match std::env::var(key) {
        Ok(raw) => match raw.trim().to_ascii_lowercase().as_str() {
            "" => default,
            "1" | "true" | "yes" | "on" => true,
            "0" | "false" | "no" | "off" => false,
            _ => panic!("Invalid boolean {key} value '{raw}'"),
        },
        Err(_) => default,
    }
}

/// Room key (`"ch:<channel_id>"` or `"ip:<ip_group>"`) -> per-room mutex.
pub type RoomEntry = Arc<Mutex<RoomState>>;
pub type RoomMap = Arc<RwLock<HashMap<String, RoomEntry>>>;

pub struct ClientState {
    pub client: ClientInfoWithoutId,
    pub tx: mpsc::Sender<WsServerMessage>,
}

/// In-memory encrypted message waiting to be replayed to offline peers.
pub struct OfflineMessage {
    pub message: WsServerRelayTextMessage,
    pub target_token: Option<String>,
    pub sender_token: String,
    pub delivered_tokens: HashSet<String>,
    pub expires_at: Instant,
}

/// State of a single signaling room (either a legacy IP group or a named channel).
pub struct RoomState {
    pub auth_hash: Option<[u8; 32]>,
    pub peers: HashMap<Uuid, ClientState>,
    pub offline_queue: VecDeque<OfflineMessage>,
    pub last_active: Instant,
}

impl RoomState {
    pub fn new(auth_hash: Option<[u8; 32]>, now: Instant) -> Self {
        Self {
            auth_hash,
            peers: HashMap::new(),
            offline_queue: VecDeque::new(),
            last_active: now,
        }
    }

    pub fn is_expired(&self, idle_ttl: Duration, now: Instant) -> bool {
        self.peers.is_empty() && now.saturating_duration_since(self.last_active) >= idle_ttl
    }

    pub fn purge_expired_offline(&mut self, now: Instant) {
        self.offline_queue.retain(|entry| entry.expires_at > now);
    }
}

pub type IpRequestCountMap = Arc<Mutex<HashMap<String, u32>>>;

/// In-memory rendezvous pipe for a single encrypted binary file relay transfer.
pub struct RelaySlot {
    pub token_hash: [u8; 32],
    pub created_at: Instant,
    pub tx: Option<mpsc::Sender<Result<Bytes, std::io::Error>>>,
    pub rx: Option<mpsc::Receiver<Result<Bytes, std::io::Error>>>,
}

pub type RelaySlotMap = Arc<Mutex<HashMap<String, RelaySlot>>>;

#[derive(Clone)]
pub struct AppState {
    /// Active rooms (both named channels and legacy IP groups).
    pub rooms: RoomMap,

    /// Map of IP groups to the number of connection requests in the current hour.
    pub request_count_map: IpRequestCountMap,

    /// Map of IP groups to the number of WebSocket messages in the current hour.
    pub message_count_map: IpRequestCountMap,

    /// Active in-memory binary relay transfer slots.
    pub relay_slots: RelaySlotMap,

    /// Reverse proxies whose `X-Forwarded-For` header is believed.
    pub trusted_proxies: Arc<TrustedProxies>,

    /// Server limits and policy settings.
    pub config: Arc<ServerConfig>,

    /// Optional persistent control plane (devices, channels, sync).
    pub control: Option<Arc<crate::control::store::ControlPlane>>,
}

impl AppState {
    pub fn new(trusted_proxies: TrustedProxies, config: ServerConfig) -> Self {
        Self {
            rooms: Arc::new(RwLock::new(HashMap::new())),
            request_count_map: Arc::new(Mutex::new(HashMap::new())),
            message_count_map: Arc::new(Mutex::new(HashMap::new())),
            relay_slots: Arc::new(Mutex::new(HashMap::new())),
            trusted_proxies: Arc::new(trusted_proxies),
            config: Arc::new(config),
            control: None,
        }
    }

    pub fn with_control_plane(mut self, control: Option<Arc<crate::control::store::ControlPlane>>) -> Self {
        self.control = control;
        self
    }

    pub fn control_plane(&self) -> Option<&Arc<crate::control::store::ControlPlane>> {
        self.control.as_ref()
    }
}

/// Purges expired offline messages from all rooms and removes idle empty rooms.
pub async fn cleanup_expired_rooms(rooms: &RoomMap, idle_ttl: Duration) {
    let now = Instant::now();
    let snapshot: Vec<(String, RoomEntry)> = {
        let map = rooms.read().await;
        map.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
    };

    let mut expired_keys = Vec::new();
    for (key, entry) in snapshot {
        let mut room = entry.lock().await;
        room.purge_expired_offline(now);
        if room.is_expired(idle_ttl, now) {
            expired_keys.push((key, entry.clone()));
        }
    }

    if !expired_keys.is_empty() {
        let mut map = rooms.write().await;
        let mut removed = 0usize;
        for (key, entry) in expired_keys {
            if let Some(current) = map.get(&key) {
                if Arc::ptr_eq(current, &entry) {
                    let is_still_expired = current.lock().await.is_expired(idle_ttl, now);
                    if is_still_expired {
                        map.remove(&key);
                        removed += 1;
                    }
                }
            }
        }
        if removed > 0 {
            tracing::info!("Cleaned up {removed} idle room(s); {} remaining", map.len());
        }
    }
}
