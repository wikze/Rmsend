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
    let app_state = AppState::new(trusted_proxies, config);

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
