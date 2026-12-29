use crate::config::error::AppError;
use crate::config::state::{AppState, RelaySlot};
use axum::body::Body;
use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::Response;
use futures_util::stream::{unfold, StreamExt};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use tokio::sync::mpsc;

const MAX_RELAY_SLOTS: usize = 64;
const RELAY_SLOT_TTL: Duration = Duration::from_secs(60);
const RELAY_CHANNEL_CAPACITY: usize = 32;
const RELAY_IO_TIMEOUT: Duration = Duration::from_secs(45);

#[derive(Deserialize, Default)]
pub struct RelayQuery {
    #[serde(default)]
    pub t: Option<String>,
    #[serde(default)]
    pub k: Option<String>,
}

fn validate_transfer_id(id: &str) -> bool {
    (8..=96).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn hash_token(token: &str) -> [u8; 32] {
    let digest = Sha256::digest(token.as_bytes());
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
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

fn verify_server_token(
    state: &AppState,
    query: &RelayQuery,
    headers: &HeaderMap,
) -> Result<(), AppError> {
    let Some(expected) = state.config.server_access_token.as_deref() else {
        return Ok(());
    };
    let provided = query
        .k
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| extract_bearer_token(headers));
    let ok = provided
        .map(|token| expected.as_bytes().ct_eq(token.as_bytes()).into())
        .unwrap_or(false);
    if !ok {
        return Err(AppError::status(
            StatusCode::FORBIDDEN,
            Some("Invalid server access token".to_string()),
        ));
    }
    Ok(())
}

fn extract_relay_token_hash(query: &RelayQuery, headers: &HeaderMap) -> Result<[u8; 32], AppError> {
    let raw = extract_header_value(headers, "x-relay-token")
        .or_else(|| query.t.as_deref().map(str::trim).filter(|s| !s.is_empty()))
        .ok_or_else(|| {
            AppError::status(
                StatusCode::UNAUTHORIZED,
                Some("Missing relay token".to_string()),
            )
        })?;
    if raw.len() > 256 {
        return Err(AppError::status(
            StatusCode::BAD_REQUEST,
            Some("Relay token too long".to_string()),
        ));
    }
    Ok(hash_token(raw))
}

fn prune_stale_slots(
    slots: &mut std::collections::HashMap<String, RelaySlot>,
    now: Instant,
) {
    slots.retain(|_, slot| now.saturating_duration_since(slot.created_at) < RELAY_SLOT_TTL);
}

/// Streams an end-to-end encrypted binary payload from sender to receiver in memory
/// without writing anything to disk.
pub async fn relay_upload(
    State(state): State<AppState>,
    Path(transfer_id): Path<String>,
    Query(query): Query<RelayQuery>,
    headers: HeaderMap,
    body: Body,
) -> Result<StatusCode, AppError> {
    verify_server_token(&state, &query, &headers)?;
    if !validate_transfer_id(&transfer_id) {
        return Err(AppError::status(
            StatusCode::BAD_REQUEST,
            Some("Invalid transfer ID".to_string()),
        ));
    }
    let token_hash = extract_relay_token_hash(&query, &headers)?;

    let tx = {
        let now = Instant::now();
        let mut slots = state.relay_slots.lock().await;
        prune_stale_slots(&mut slots, now);

        if !slots.contains_key(&transfer_id) {
            if slots.len() >= MAX_RELAY_SLOTS {
                return Err(AppError::status(
                    StatusCode::SERVICE_UNAVAILABLE,
                    Some("Relay capacity reached".to_string()),
                ));
            }
            let (tx, rx) = mpsc::channel(RELAY_CHANNEL_CAPACITY);
            slots.insert(
                transfer_id.clone(),
                RelaySlot {
                    token_hash,
                    created_at: now,
                    tx: Some(tx),
                    rx: Some(rx),
                },
            );
        }

        let slot = slots.get_mut(&transfer_id).expect("slot exists");
        let matched: bool = slot.token_hash.ct_eq(&token_hash).into();
        if !matched {
            return Err(AppError::status(
                StatusCode::FORBIDDEN,
                Some("Invalid relay token".to_string()),
            ));
        }
        let tx = slot.tx.take().ok_or_else(|| {
            AppError::status(
                StatusCode::CONFLICT,
                Some("Upload already attached for this transfer".to_string()),
            )
        })?;
        if slot.rx.is_none() {
            slots.remove(&transfer_id);
        }
        tx
    };

    let max_bytes = state.config.max_relay_file_bytes;
    let mut total_bytes = 0usize;
    let mut stream = body.into_data_stream();

    while let Some(chunk_res) = stream.next().await {
        let chunk = chunk_res.map_err(|e| {
            AppError::status(StatusCode::BAD_REQUEST, Some(format!("Read error: {e}")))
        })?;
        total_bytes = total_bytes.saturating_add(chunk.len());
        if total_bytes > max_bytes {
            let _ = tx
                .try_send(Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "relay payload exceeded limit",
                )));
            return Err(AppError::status(
                StatusCode::PAYLOAD_TOO_LARGE,
                Some("Relay file exceeds server limit".to_string()),
            ));
        }
        match tokio::time::timeout(RELAY_IO_TIMEOUT, tx.send(Ok(chunk))).await {
            Ok(Ok(())) => {}
            Ok(Err(_)) => {
                return Err(AppError::status(
                    StatusCode::GONE,
                    Some("Receiver disconnected".to_string()),
                ));
            }
            Err(_) => {
                return Err(AppError::status(
                    StatusCode::REQUEST_TIMEOUT,
                    Some("Timed out waiting for receiver".to_string()),
                ));
            }
        }
    }

    Ok(StatusCode::OK)
}

/// Streams an end-to-end encrypted binary payload to the receiver in memory.
pub async fn relay_download(
    State(state): State<AppState>,
    Path(transfer_id): Path<String>,
    Query(query): Query<RelayQuery>,
    headers: HeaderMap,
) -> Result<Response<Body>, AppError> {
    verify_server_token(&state, &query, &headers)?;
    if !validate_transfer_id(&transfer_id) {
        return Err(AppError::status(
            StatusCode::BAD_REQUEST,
            Some("Invalid transfer ID".to_string()),
        ));
    }
    let token_hash = extract_relay_token_hash(&query, &headers)?;

    let rx = {
        let now = Instant::now();
        let mut slots = state.relay_slots.lock().await;
        prune_stale_slots(&mut slots, now);

        if !slots.contains_key(&transfer_id) {
            if slots.len() >= MAX_RELAY_SLOTS {
                return Err(AppError::status(
                    StatusCode::SERVICE_UNAVAILABLE,
                    Some("Relay capacity reached".to_string()),
                ));
            }
            let (tx, rx) = mpsc::channel(RELAY_CHANNEL_CAPACITY);
            slots.insert(
                transfer_id.clone(),
                RelaySlot {
                    token_hash,
                    created_at: now,
                    tx: Some(tx),
                    rx: Some(rx),
                },
            );
        }

        let slot = slots.get_mut(&transfer_id).expect("slot exists");
        let matched: bool = slot.token_hash.ct_eq(&token_hash).into();
        if !matched {
            return Err(AppError::status(
                StatusCode::FORBIDDEN,
                Some("Invalid relay token".to_string()),
            ));
        }
        let rx = slot.rx.take().ok_or_else(|| {
            AppError::status(
                StatusCode::CONFLICT,
                Some("Download already attached for this transfer".to_string()),
            )
        })?;
        if slot.tx.is_none() {
            slots.remove(&transfer_id);
        }
        rx
    };

    let body_stream = unfold(rx, |mut rx| async move {
        match tokio::time::timeout(RELAY_IO_TIMEOUT, rx.recv()).await {
            Ok(Some(item)) => Some((item, rx)),
            Ok(None) => None,
            Err(_) => Some((
                Err(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "timed out waiting for sender",
                )),
                rx,
            )),
        }
    });

    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/octet-stream")
        .header(header::CACHE_CONTROL, "no-store")
        .body(Body::from_stream(body_stream))
        .map_err(|_| AppError::status(StatusCode::INTERNAL_SERVER_ERROR, None))
}
