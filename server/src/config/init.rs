use crate::config::scheduler;
use crate::config::state::{AppState, ServerConfig};
use crate::util::proxy::TrustedProxies;
use tracing::Level;

pub async fn init() -> AppState {
    // Set up tracing / logging
    tracing_subscriber::fmt().with_max_level(Level::INFO).init();

    tracing::info!("Starting Rmsend WebRTC & channel signaling server...");

    // Initialize the AppState
    let trusted_proxies = TrustedProxies::from_env().unwrap_or_else(|e| panic!("{e}"));
    if trusted_proxies.len() == 0 {
        tracing::info!("TRUSTED_PROXIES is empty: X-Forwarded-For is ignored");
    } else {
        tracing::info!(
            "Trusting X-Forwarded-For from {} proxy address(es) / range(s)",
            trusted_proxies.len()
        );
    }

    let config = ServerConfig::from_env();
    tracing::info!(
        "Channel mode enabled (max_channels={}, max_peers_per_channel={}, require_password={}, server_token={}, offline_ttl={}s, max_offline_per_channel={})",
        config.max_channels,
        config.max_peers_per_channel,
        config.require_channel_password,
        config.server_access_token.is_some(),
        config.offline_message_ttl.as_secs(),
        config.max_offline_messages_per_channel,
    );

    let channel_idle_ttl = config.channel_idle_ttl;
    let mut app_state = AppState::new(trusted_proxies, config);

    if crate::control::store::control_plane_enabled_from_env() {
        let data_dir = crate::control::store::data_dir_from_env();
        let db_existed = data_dir.join("control.db").exists();
        match crate::control::store::load_or_create_master_key(&data_dir) {
            Ok(master_key) => {
                let mut opts = crate::control::store::ControlOptions::default();
                opts.probe_ports = crate::control::store::probe_ports_from_env();
                opts.backup_on_open = db_existed;
                match crate::control::store::ControlPlane::open(&data_dir, master_key, opts) {
                    Ok(cp) => {
                        let cp = std::sync::Arc::new(cp);
                        tracing::info!(
                            "Control plane enabled (data_dir={}, server_id={}, claim={})",
                            data_dir.display(),
                            cp.server_id(),
                            cp.claim_public_state()
                        );
                        if cp.claim_public_state() == "unclaimed" {
                            // Ensure reopen-claim semantics: unclaimed window open for first device.
                            tracing::info!("Server is unclaimed: first registered device with deployment claim code (or open window) becomes owner");
                        }
                        app_state = app_state.with_control_plane(Some(cp.clone()));
                        spawn_password_rotation_watcher(app_state.clone(), cp);
                    }
                    Err(e) => {
                        panic!("Failed to open control plane database in {}: {e}", data_dir.display());
                    }
                }
            }
            Err(e) => panic!("Failed to load/create master key: {e}"),
        }
    } else {
        tracing::info!("Control plane disabled by RMSEND_CONTROL_PLANE_ENABLED=false");
    }

    // Setup scheduler
    scheduler::configure_scheduling(
        app_state.request_count_map.clone(),
        app_state.message_count_map.clone(),
        app_state.rooms.clone(),
        channel_idle_ttl,
    )
    .await
    .expect("Error configuring scheduler");

    app_state
}

fn spawn_password_rotation_watcher(state: AppState, cp: std::sync::Arc<crate::control::store::ControlPlane>) {
    let mut rx = cp.subscribe_password_changes();
    tokio::spawn(async move {
        while let Ok(channel_id) = rx.recv().await {
            let room_key = format!("ch:{channel_id}");
            let entry = state.rooms.read().await.get(&room_key).cloned();
            let Some(entry) = entry else { continue };
            match cp.channel_auth_lookup(&channel_id) {
                crate::control::store::ChannelAuthLookup::Active { auth_hash, .. } => {
                    let mut room = entry.lock().await;
                    room.auth_hash = Some(auth_hash);
                    tracing::info!("Updated WS room auth hash after password rotation for channel {channel_id}");
                }
                _ => {}
            }
        }
    });
}
