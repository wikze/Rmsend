//! Axum handlers for the Rmsend control plane.

use crate::config::state::AppState;
use crate::control::auth::{authenticate, verify_headers_for_device, HEADER_DEVICE};
use crate::control::store::{
    normalize_entry_url, ControlError, API_VERSION,
};
use axum::body::Bytes;
use axum::extract::ws::{Message, WebSocket};
use axum::extract::{ConnectInfo, Path, Query, Request, State, WebSocketUpgrade};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, patch, post};
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use serde_json::{json, Value};
use std::net::SocketAddr;
use tokio::sync::mpsc;

pub const MAX_CONTROL_BODY: usize = 256 * 1024;

pub fn control_routes() -> Router<AppState> {
    Router::new()
        .route("/.well-known/rmsend", get(well_known_handler))
        .route("/rmsend/v1/device/register", post(register_handler))
        .route("/rmsend/v1/device/request/{id}", get(request_status_handler))
        .route("/rmsend/v1/device/pending", get(pending_handler))
        .route("/rmsend/v1/device/approve", post(approve_handler))
        .route("/rmsend/v1/device/reject", post(reject_handler))
        .route("/rmsend/v1/device/list", get(device_list_handler))
        .route("/rmsend/v1/device/revoke", post(revoke_handler))
        .route("/rmsend/v1/sync", get(sync_handler))
        .route("/rmsend/v1/channels", post(create_channel_handler))
        .route(
            "/rmsend/v1/channels/{channel_id}",
            patch(update_channel_handler).delete(delete_channel_handler),
        )
        .route("/rmsend/v1/channels/{channel_id}/invite", post(create_invite_handler))
        .route(
            "/rmsend/v1/channels/{channel_id}/invite/{invite_id}",
            post(revoke_invite_handler),
        )
        .route("/rmsend/v1/control/ws", get(control_ws_handler))
}

fn entry_from_headers(headers: &HeaderMap) -> Option<String> {
    let host = headers.get(header::HOST)?.to_str().ok()?.trim();
    if host.is_empty() {
        return None;
    }
    // Never adopt loopback/unspecified Host values (e.g. install.sh's local
    // health probe to 127.0.0.1:3000) as the server's public entry URL.
    let host_name = if host.starts_with('[') {
        host.split(']').next().unwrap_or(host).trim_start_matches('[')
    } else {
        host.rsplit_once(':').map(|(h, _)| h).unwrap_or(host)
    };
    let lower = host_name.to_ascii_lowercase();
    if matches!(lower.as_str(), "localhost" | "127.0.0.1" | "0.0.0.0" | "::1" | "::") {
        return None;
    }
    let proto = headers.get("x-forwarded-proto").and_then(|v| v.to_str().ok()).map(str::trim).unwrap_or("https");
    let scheme = if proto.eq_ignore_ascii_case("http") { "http" } else { "https" };
    Some(format!("{scheme}://{host}"))
}

fn enabled(state: &AppState) -> Result<(), ControlError> {
    if state.control_plane().is_some() {
        Ok(())
    } else {
        Err(ControlError::not_found("not_found", "Not Found"))
    }
}

pub async fn well_known_handler(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if state.control_plane().is_none() {
        return StatusCode::NOT_FOUND.into_response();
    }
    let cp = state.control_plane().unwrap();
    let fallback_entry = entry_from_headers(&headers);
    if cp.entry_url().is_none() {
        if let Some(entry) = &fallback_entry {
            let _ = cp.set_entry_url_local(entry, "well-known-auto");
        }
    }
    let body = cp.well_known_with_fallback(state.config.max_relay_file_bytes as u64, fallback_entry.as_deref());
    let mut resp = (StatusCode::OK, Json(body)).into_response();
    resp.headers_mut().insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    resp
}

async fn parse_json(req: Request) -> Result<(HeaderMap, axum::http::Uri, axum::http::Method, Bytes, Value), ControlError> {
    let (parts, body) = req.into_parts();
    let bytes = axum::body::to_bytes(body, MAX_CONTROL_BODY)
        .await
        .map_err(|_| ControlError::new(StatusCode::PAYLOAD_TOO_LARGE, "body_too_large", "请求体过大"))?;
    let value = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice::<Value>(&bytes).map_err(|_| ControlError::bad_request("invalid_json", "请求体不是有效 JSON"))?
    };
    Ok((parts.headers, parts.uri, parts.method, bytes, value))
}

fn str_field<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(|x| x.as_str()).map(str::trim).filter(|s| !s.is_empty())
}

pub async fn register_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (_headers, _uri, _method, _raw, body) = parse_json(req).await?;
    let name = str_field(&body, "name").unwrap_or("未命名设备");
    let platform = str_field(&body, "platform").unwrap_or("unknown");
    let public_key = str_field(&body, "publicKey").or_else(|| str_field(&body, "public_key")).ok_or_else(|| {
        ControlError::bad_request("invalid_request", "缺少 publicKey")
    })?;
    let claim_code = str_field(&body, "claimCode").or_else(|| str_field(&body, "claim_code"));
    let cp = state.control_plane().unwrap();
    let out = cp.register_device(name, platform, public_key, claim_code)?;
    Ok(Json(out).into_response())
}

pub async fn request_status_handler(
    State(state): State<AppState>,
    Path(request_id): Path<String>,
    req: Request,
) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, _) = parse_json(req).await?;
    let device_id = headers.get(HEADER_DEVICE).and_then(|v| v.to_str().ok()).unwrap_or("");
    let device = crate::control::auth::authenticate_allow_pending(&state, &method, &uri, &headers, &raw)?;
    if device.id != device_id {
        return Err(ControlError::unauthorized());
    }
    let out = state.control_plane().unwrap().request_status(&device.id, &request_id)?;
    Ok(Json(out).into_response())
}

pub async fn pending_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, _) = parse_json(req).await?;
    authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let out = state.control_plane().unwrap().list_pending()?;
    Ok(Json(out).into_response())
}

pub async fn approve_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let request_id = str_field(&body, "requestId").ok_or_else(|| ControlError::bad_request("invalid_request", "缺少 requestId"))?;
    let code = str_field(&body, "code").or_else(|| str_field(&body, "verificationCode")).ok_or_else(|| ControlError::bad_request("invalid_request", "缺少验证码 code"))?;
    let role = str_field(&body, "role").unwrap_or("owner");
    let target_key = str_field(&body, "publicKey").or_else(|| str_field(&body, "targetPublicKey")).ok_or_else(|| ControlError::bad_request("invalid_request", "缺少目标设备公钥 publicKey"))?;
    let signature = str_field(&body, "approvalSignature").or_else(|| str_field(&body, "signature")).ok_or_else(|| ControlError::bad_request("invalid_request", "缺少批准签名 approvalSignature"))?;
    let cp = state.control_plane().unwrap();
    // Verify approver is still active owner in store (defense in depth).
    if cp.find_device(&actor.id).map(|d| d.status != "active" || d.role != "owner").unwrap_or(true) {
        return Err(ControlError::unauthorized());
    }
    let out = cp.approve_device(&actor, request_id, code, role, target_key, signature)?;
    Ok(Json(out).into_response())
}

pub async fn reject_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let request_id = str_field(&body, "requestId").ok_or_else(|| ControlError::bad_request("invalid_request", "缺少 requestId"))?;
    let out = state.control_plane().unwrap().reject_request(&actor, request_id)?;
    Ok(Json(out).into_response())
}

pub async fn device_list_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, _) = parse_json(req).await?;
    authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let out = state.control_plane().unwrap().list_devices()?;
    Ok(Json(out).into_response())
}

pub async fn revoke_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let target_id = str_field(&body, "deviceId").or_else(|| str_field(&body, "targetDeviceId")).ok_or_else(|| ControlError::bad_request("invalid_request", "缺少 deviceId"))?;
    let out = state.control_plane().unwrap().revoke_device(&actor, target_id)?;
    Ok(Json(out).into_response())
}

#[derive(Debug, Deserialize)]
pub struct SyncQuery {
    #[serde(default)]
    pub since: Option<i64>,
}

pub async fn sync_handler(
    State(state): State<AppState>,
    Query(query): Query<SyncQuery>,
    req: Request,
) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, _) = parse_json(req).await?;
    authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let cp = state.control_plane().unwrap();
    let since = query.since.unwrap_or(0).max(0);
    if since == 0 {
        let out = cp.sync_snapshot()?;
        return Ok(Json(out).into_response());
    }
    match cp.sync_since(since)? {
        Some(out) => Ok(Json(out).into_response()),
        None => {
            let current = cp.current_revision();
            let mut err = ControlError::conflict("revision_ahead", "本地 revision 大于服务器版本，需要全量重取");
            err.extra = Some(json!({"serverRevision": current, "resetRequired": true}));
            Err(err)
        }
    }
}

fn if_match_header(headers: &HeaderMap) -> Result<Option<i64>, ControlError> {
    let Some(raw) = headers.get("if-match").and_then(|v| v.to_str().ok()).map(str::trim) else {
        return Ok(None);
    };
    let cleaned = raw.trim_matches('"').trim_start_matches("W/").trim_matches('"');
    let val: i64 = cleaned.parse().map_err(|_| ControlError::bad_request("invalid_if_match", "If-Match 必须为整数 revision"))?;
    Ok(Some(val))
}

pub async fn create_channel_handler(State(state): State<AppState>, req: Request) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let name = str_field(&body, "name");
    let channel_id = str_field(&body, "channelId").or_else(|| str_field(&body, "channel_id"));
    let password = str_field(&body, "password");
    let cp = state.control_plane().unwrap();
    let (channel, revision) = cp.create_channel(&actor, name, channel_id, password)?;
    let mut resp = (StatusCode::CREATED, Json(json!({"channel": channel, "revision": revision}))).into_response();
    if let Ok(v) = HeaderValue::from_str(&revision.to_string()) {
        resp.headers_mut().insert("etag", v);
    }
    Ok(resp)
}

pub async fn update_channel_handler(
    State(state): State<AppState>,
    Path(channel_id): Path<String>,
    req: Request,
) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let if_match = if_match_header(&headers)?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let name = body.get("name").and_then(|v| v.as_str());
    let password = body.get("password").and_then(|v| v.as_str());
    let rotate = body.get("rotate").and_then(|v| v.as_bool()).unwrap_or(false);
    let out = state.control_plane().unwrap().update_channel(&actor, &channel_id, if_match, name, password, rotate)?;
    Ok(Json(out).into_response())
}

#[derive(Debug, Deserialize)]
struct DeleteBody {
    #[serde(default)]
    confirm_name: Option<String>,
}

pub async fn delete_channel_handler(
    State(state): State<AppState>,
    Path(channel_id): Path<String>,
    req: Request,
) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let if_match = if_match_header(&headers)?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    if !body.is_null() {
        if let Ok(parsed) = serde_json::from_value::<DeleteBody>(body.clone()) {
            if let Some(expected) = parsed.confirm_name {
                if !expected.trim().is_empty() {
                    let existing = state.control_plane().unwrap().sync_snapshot()?;
                    let matched = existing["channels"].as_array().map(|arr| {
                        arr.iter().any(|c| c["channelId"].as_str() == Some(channel_id.as_str()) && c["name"].as_str() == Some(expected.trim()))
                    }).unwrap_or(false);
                    if !matched {
                        return Err(ControlError::bad_request("confirm_name_mismatch", "确认频道名不匹配"));
                    }
                }
            }
        }
    }
    let out = state.control_plane().unwrap().delete_channel(&actor, &channel_id, if_match)?;
    Ok(Json(out).into_response())
}

pub async fn create_invite_handler(
    State(state): State<AppState>,
    Path(channel_id): Path<String>,
    req: Request,
) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, body) = parse_json(req).await?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let expires = body.get("expiresInSecs").and_then(|v| v.as_i64());
    let out = state.control_plane().unwrap().create_invite(&actor, &channel_id, expires)?;
    Ok((StatusCode::CREATED, Json(out)).into_response())
}

pub async fn revoke_invite_handler(
    State(state): State<AppState>,
    Path((channel_id, invite_id)): Path<(String, String)>,
    req: Request,
) -> Result<Response, ControlError> {
    enabled(&state)?;
    let (headers, uri, method, raw, _) = parse_json(req).await?;
    let actor = authenticate(&state, &method, &uri, &headers, &raw, true)?;
    let id: i64 = invite_id.parse().map_err(|_| ControlError::bad_request("invalid_invite", "inviteId 无效"))?;
    let out = state.control_plane().unwrap().revoke_invite(&actor, &channel_id, id)?;
    Ok(Json(out).into_response())
}

/// Control push WebSocket: signed upgrade with `X-Rmsend-Device/Timestamp/Signature`
/// for method GET and path `/rmsend/v1/control/ws`. Requires an active owner.
pub async fn control_ws_handler(
    State(state): State<AppState>,
    ws: WebSocketUpgrade,
    ConnectInfo(_addr): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
) -> Response {
    if state.control_plane().is_none() {
        return StatusCode::NOT_FOUND.into_response();
    }
    let Some(device_id) = headers.get(HEADER_DEVICE).and_then(|v| v.to_str().ok()).map(str::to_string) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let cp = state.control_plane().unwrap().clone();
    let Some(device) = cp.find_device(&device_id) else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    if device.status != "active" || device.role != "owner" {
        return StatusCode::FORBIDDEN.into_response();
    }
    if !verify_headers_for_device(&device.public_key, &axum::http::Method::GET, "/rmsend/v1/control/ws", b"", &headers) {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    ws.on_upgrade(move |socket| handle_control_socket(cp, device_id, socket))
}

async fn handle_control_socket(cp: std::sync::Arc<crate::control::store::ControlPlane>, device_id: String, socket: WebSocket) {
    let (mut sender, mut receiver) = socket.split();
    let (tx, mut rx) = mpsc::channel::<String>(64);
    let sub_id = cp.register_subscriber(&device_id, tx);
    let hello = json!({"type": "hello", "serverId": cp.server_id(), "revision": cp.current_revision()}).to_string();
    if sender.send(Message::Text(hello.into())).await.is_err() {
        cp.unregister_subscriber(&device_id, sub_id);
        return;
    }

    // Re-verify device active every 30s so revoked devices get disconnected.
    let mut check = tokio::time::interval(std::time::Duration::from_secs(30));
    check.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    loop {
        tokio::select! {
            _ = check.tick() => {
                let alive = cp.find_device(&device_id).map(|d| d.status == "active").unwrap_or(false);
                if !alive {
                    let _ = sender.send(Message::Text(json!({"type": "device.revoked", "deviceId": device_id}).to_string().into())).await;
                    let _ = sender.close().await;
                    break;
                }
            }
            outgoing = rx.recv() => {
                match outgoing {
                    Some(text) => {
                        if text.contains("\"device.revoked\"") && text.contains(&device_id) {
                            let _ = sender.send(Message::Text(text.into())).await;
                            let _ = sender.close().await;
                            break;
                        }
                        if sender.send(Message::Text(text.into())).await.is_err() {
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

/// Local operator helper used by CLI / install.sh `set-entry-url` pre-check:
/// verifies URL shape only (network reachability probe is done by install.sh).
pub fn normalize_entry_for_operator(url: &str) -> Result<String, String> {
    normalize_entry_url(url).map_err(|e| e.to_string())
}

#[allow(dead_code)]
pub fn unused_api_version() -> i64 {
    API_VERSION
}
