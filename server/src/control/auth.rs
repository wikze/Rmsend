//! HTTP Ed25519 device authentication for the control plane.

use crate::config::state::AppState;
use crate::control::store::{now_secs, sha256_hex_bytes, verify_signature_b64, ControlError, DeviceRecord};
use axum::http::{HeaderMap, Method, Uri};

pub const HEADER_DEVICE: &str = "x-rmsend-device";
pub const HEADER_TIMESTAMP: &str = "x-rmsend-timestamp";
pub const HEADER_SIGNATURE: &str = "x-rmsend-signature";
pub const HEADER_NONCE: &str = "x-rmsend-nonce";

fn header_str<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name)?.to_str().ok().map(str::trim).filter(|s| !s.is_empty())
}

/// Canonical string signed by the device private key:
/// `rmsend-auth-v1\n{method}\n{path}\n{sha256_hex(body)}\n{timestamp}`.
pub fn canonical_auth_message(method: &str, path: &str, body: &[u8], timestamp: i64) -> String {
    format!("rmsend-auth-v1\n{method}\n{path}\n{}\n{timestamp}", sha256_hex_bytes(body))
}

pub fn approval_message(server_id: &str, request_id: &str, code: &str, target_public_key_pem: &str) -> String {
    format!("rmsend-approve-v1\n{server_id}\n{request_id}\n{code}\n{target_public_key_pem}")
}

/// Verifies the signed request and returns the device record.
/// Only active devices are accepted; when `require_owner` is true, role must be owner.
/// Write requests must carry a unique `X-Rmsend-Nonce` header.
pub fn authenticate(
    state: &AppState,
    method: &Method,
    uri: &Uri,
    headers: &HeaderMap,
    body: &[u8],
    require_owner: bool,
) -> Result<DeviceRecord, ControlError> {
    authenticate_inner(state, method, uri, headers, body, require_owner, false)
}

/// Like `authenticate`, but also accepts `pending` devices so a newly registered
/// device can poll its own request status (`GET /device/request/{id}`).
pub fn authenticate_allow_pending(
    state: &AppState,
    method: &Method,
    uri: &Uri,
    headers: &HeaderMap,
    body: &[u8],
) -> Result<DeviceRecord, ControlError> {
    authenticate_inner(state, method, uri, headers, body, false, true)
}

fn authenticate_inner(
    state: &AppState,
    method: &Method,
    uri: &Uri,
    headers: &HeaderMap,
    body: &[u8],
    require_owner: bool,
    allow_pending: bool,
) -> Result<DeviceRecord, ControlError> {
    let cp = state.control_plane().ok_or_else(|| ControlError::not_found("disabled", "控制面未启用"))?;
    let device_id = header_str(headers, HEADER_DEVICE).ok_or_else(ControlError::unauthorized)?;
    let ts_raw = header_str(headers, HEADER_TIMESTAMP).ok_or_else(ControlError::unauthorized)?;
    let signature = header_str(headers, HEADER_SIGNATURE).ok_or_else(ControlError::unauthorized)?;
    let timestamp: i64 = ts_raw.parse().map_err(|_| ControlError::unauthorized())?;
    let now = now_secs();
    let tolerance = cp.options.timestamp_tolerance.as_secs() as i64;
    if (now - timestamp).abs() > tolerance {
        return Err(ControlError::unauthorized());
    }

    let message = canonical_auth_message(method.as_str(), uri.path(), body, timestamp);

    let Some(device) = cp.find_device(device_id) else {
        return Err(ControlError::unauthorized());
    };
    if device.status == "revoked" {
        return Err(ControlError::forbidden("device_revoked", "该设备已被撤销"));
    }
    if device.status != "active" && !(allow_pending && device.status == "pending") {
        return Err(ControlError::unauthorized());
    }
    if !verify_signature_b64(&device.public_key, message.as_bytes(), signature) {
        return Err(ControlError::unauthorized());
    }

    let is_write = !method.eq(&Method::GET) && !method.eq(&Method::HEAD) && !method.eq(&Method::OPTIONS);
    if is_write {
        let nonce = header_str(headers, HEADER_NONCE).ok_or_else(|| {
            ControlError::bad_request("nonce_required", "控制面写操作必须携带 X-Rmsend-Nonce 防重放随机串")
        })?;
        if nonce.len() < 8 || nonce.len() > 128 {
            return Err(ControlError::bad_request("invalid_nonce", "nonce 长度需在 8-128 之间"));
        }
        if !cp.consume_nonce(nonce, &device.id) {
            return Err(ControlError::new(axum::http::StatusCode::CONFLICT, "replay_detected", "重复请求 nonce"));
        }
    }

    if require_owner && device.role != "owner" {
        return Err(ControlError::forbidden("owner_only", "仅所有者设备可操作"));
    }
    Ok(device)
}

/// Verifies a signature in an HTTP upgrade request (used for WS owner subscriptions).
pub fn verify_headers_for_device(
    public_key: &str,
    method: &Method,
    path: &str,
    body: &[u8],
    headers: &HeaderMap,
) -> bool {
    let Some(ts_raw) = header_str(headers, HEADER_TIMESTAMP) else {
        return false;
    };
    let Ok(ts) = ts_raw.parse::<i64>() else {
        return false;
    };
    let now = now_secs();
    if (now - ts).abs() > 300 {
        return false;
    }
    let Some(sig) = header_str(headers, HEADER_SIGNATURE) else {
        return false;
    };
    let message = canonical_auth_message(method.as_str(), path, body, ts);
    verify_signature_b64(public_key, message.as_bytes(), sig)
}
