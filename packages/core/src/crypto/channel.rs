use crate::util::base64;
use anyhow::{anyhow, Result};
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, CHACHA20_POLY1305};
use ring::hkdf;
use ring::hmac;
use ring::pbkdf2;
use ring::rand::{SecureRandom, SystemRandom};
use std::num::NonZeroU32;

const PBKDF2_ITERATIONS: u32 = 100_000;
const NONCE_LEN: usize = 12;
const SERVER_CONFIG_SALT_LEN: usize = 16;
const SERVER_CONFIG_VERSION: u8 = 0x01;
const SERVER_CONFIG_AAD: &[u8] = b"rmsend-server-config:v1";
pub const CHANNEL_TICKET_PREFIX: &str = "tkt_";

/// Keys derived from a channel ID and password.
///
/// `auth_token` is sent to the signaling server for password verification (the
/// server hashes it again before storing in memory). `e2e_key` never leaves
/// clients and is used for ChaCha20-Poly1305 end-to-end encryption of relayed
/// text and clipboard payloads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChannelKeys {
    pub auth_token: String,
    pub e2e_key: [u8; 32],
}

struct KeyBytes(usize);

impl hkdf::KeyType for KeyBytes {
    fn len(&self) -> usize {
        self.0
    }
}

/// Derives independent authentication and end-to-end encryption keys from a
/// channel ID and password using PBKDF2-HMAC-SHA256 followed by HKDF-SHA256.
pub fn derive_channel_keys(channel_id: &str, password: &str) -> ChannelKeys {
    let salt = format!("rmsend-channel-v1:{channel_id}");
    let mut master_key = [0u8; 32];
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(PBKDF2_ITERATIONS).expect("non-zero iterations"),
        salt.as_bytes(),
        password.as_bytes(),
        &mut master_key,
    );

    let prk = hkdf::Salt::new(hkdf::HKDF_SHA256, b"rmsend-hkdf-v1").extract(&master_key);

    let mut auth_bytes = [0u8; 32];
    prk.expand(&[b"auth-token"], KeyBytes(32))
        .expect("valid HKDF output length")
        .fill(&mut auth_bytes)
        .expect("HKDF expand failed");

    let mut e2e_key = [0u8; 32];
    prk.expand(&[b"e2e-aead"], KeyBytes(32))
        .expect("valid HKDF output length")
        .fill(&mut e2e_key)
        .expect("HKDF expand failed");

    ChannelKeys {
        auth_token: base64::encode(&auth_bytes),
        e2e_key,
    }
}

/// Encrypts UTF-8 text for a specific channel using ChaCha20-Poly1305 with the
/// channel ID bound as associated data (AAD).
///
/// Returns `(nonce_b64, ciphertext_b64)` encoded as unpadded URL-safe base64.
pub fn encrypt_channel_text(
    e2e_key: &[u8; 32],
    channel_id: &str,
    plaintext: &str,
) -> Result<(String, String)> {
    let rng = SystemRandom::new();
    let mut nonce_bytes = [0u8; NONCE_LEN];
    rng.fill(&mut nonce_bytes)
        .map_err(|_| anyhow!("Failed to generate random nonce"))?;

    let unbound_key = UnboundKey::new(&CHACHA20_POLY1305, e2e_key)
        .map_err(|_| anyhow!("Failed to initialize AEAD key"))?;
    let key = LessSafeKey::new(unbound_key);

    let mut in_out = plaintext.as_bytes().to_vec();
    key.seal_in_place_append_tag(
        Nonce::assume_unique_for_key(nonce_bytes),
        Aad::from(channel_id.as_bytes()),
        &mut in_out,
    )
    .map_err(|_| anyhow!("Failed to encrypt channel text"))?;

    Ok((base64::encode(&nonce_bytes), base64::encode(&in_out)))
}

/// Decrypts a ChaCha20-Poly1305 channel text payload produced by
/// [`encrypt_channel_text`].
pub fn decrypt_channel_text(
    e2e_key: &[u8; 32],
    channel_id: &str,
    nonce_b64: &str,
    ciphertext_b64: &str,
) -> Result<String> {
    let nonce_vec = base64::decode(nonce_b64).map_err(|e| anyhow!("Invalid nonce base64: {e}"))?;
    let nonce_bytes: [u8; NONCE_LEN] = nonce_vec
        .try_into()
        .map_err(|_| anyhow!("Invalid nonce length (expected {NONCE_LEN} bytes)"))?;

    let mut in_out =
        base64::decode(ciphertext_b64).map_err(|e| anyhow!("Invalid ciphertext base64: {e}"))?;

    let unbound_key = UnboundKey::new(&CHACHA20_POLY1305, e2e_key)
        .map_err(|_| anyhow!("Failed to initialize AEAD key"))?;
    let key = LessSafeKey::new(unbound_key);

    let plaintext = key
        .open_in_place(
            Nonce::assume_unique_for_key(nonce_bytes),
            Aad::from(channel_id.as_bytes()),
            &mut in_out,
        )
        .map_err(|_| anyhow!("Failed to decrypt channel text"))?;

    String::from_utf8(plaintext.to_vec())
        .map_err(|e| anyhow!("Decrypted payload is not valid UTF-8: {e}"))
}

fn hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

/// Derives a scoped single-channel guest ticket from a server access token.
///
/// The server can verify this statelessly using the same `SERVER_ACCESS_TOKEN`.
/// Guests possessing a ticket can join only `channel_id` and cannot reuse the
/// server to create or join other channels.
pub fn derive_channel_ticket(server_token: &str, channel_id: &str) -> String {
    let key = hmac::Key::new(hmac::HMAC_SHA256, server_token.as_bytes());
    let msg = format!("rmsend-channel-ticket:v1:{}", channel_id.trim());
    let tag = hmac::sign(&key, msg.as_bytes());
    format!("{CHANNEL_TICKET_PREFIX}{}", hex_lower(tag.as_ref()))
}

/// Constant-time verification of a scoped single-channel guest ticket.
pub fn verify_channel_ticket(server_token: &str, channel_id: &str, provided: &str) -> bool {
    if !provided.starts_with(CHANNEL_TICKET_PREFIX) {
        return false;
    }
    let expected = derive_channel_ticket(server_token, channel_id);
    let a = expected.as_bytes();
    let b = provided.as_bytes();
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Encrypts a server profile JSON string with a user-chosen security password
/// using PBKDF2-HMAC-SHA256 + ChaCha20-Poly1305.
///
/// Output format (unpadded URL-safe base64): `version(1) || salt(16) || nonce(12) || ciphertext+tag`.
pub fn encrypt_server_config(password: &str, plaintext_json: &str) -> Result<String> {
    if password.is_empty() {
        return Err(anyhow!("Security password cannot be empty"));
    }
    let rng = SystemRandom::new();
    let mut salt = [0u8; SERVER_CONFIG_SALT_LEN];
    let mut nonce_bytes = [0u8; NONCE_LEN];
    rng.fill(&mut salt)
        .map_err(|_| anyhow!("Failed to generate random salt"))?;
    rng.fill(&mut nonce_bytes)
        .map_err(|_| anyhow!("Failed to generate random nonce"))?;

    let mut derived_key = [0u8; 32];
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(PBKDF2_ITERATIONS).expect("non-zero iterations"),
        &salt,
        password.as_bytes(),
        &mut derived_key,
    );

    let unbound_key = UnboundKey::new(&CHACHA20_POLY1305, &derived_key)
        .map_err(|_| anyhow!("Failed to initialize AEAD key"))?;
    let key = LessSafeKey::new(unbound_key);

    let mut in_out = plaintext_json.as_bytes().to_vec();
    key.seal_in_place_append_tag(
        Nonce::assume_unique_for_key(nonce_bytes),
        Aad::from(SERVER_CONFIG_AAD),
        &mut in_out,
    )
    .map_err(|_| anyhow!("Failed to encrypt server config"))?;

    let mut packed = Vec::with_capacity(1 + SERVER_CONFIG_SALT_LEN + NONCE_LEN + in_out.len());
    packed.push(SERVER_CONFIG_VERSION);
    packed.extend_from_slice(&salt);
    packed.extend_from_slice(&nonce_bytes);
    packed.extend_from_slice(&in_out);
    Ok(base64::encode(&packed))
}

/// Decrypts an encrypted server profile produced by [`encrypt_server_config`].
pub fn decrypt_server_config(password: &str, encoded: &str) -> Result<String> {
    if password.is_empty() {
        return Err(anyhow!("Security password cannot be empty"));
    }
    let bytes = base64::decode(encoded.trim()).map_err(|e| anyhow!("Invalid base64: {e}"))?;
    let header_len = 1 + SERVER_CONFIG_SALT_LEN + NONCE_LEN;
    if bytes.len() < header_len + 16 || bytes[0] != SERVER_CONFIG_VERSION {
        return Err(anyhow!("Invalid or unsupported encrypted server config"));
    }

    let salt = &bytes[1..1 + SERVER_CONFIG_SALT_LEN];
    let nonce_bytes: [u8; NONCE_LEN] = bytes[1 + SERVER_CONFIG_SALT_LEN..header_len]
        .try_into()
        .map_err(|_| anyhow!("Invalid nonce"))?;
    let mut in_out = bytes[header_len..].to_vec();

    let mut derived_key = [0u8; 32];
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(PBKDF2_ITERATIONS).expect("non-zero iterations"),
        salt,
        password.as_bytes(),
        &mut derived_key,
    );

    let unbound_key = UnboundKey::new(&CHACHA20_POLY1305, &derived_key)
        .map_err(|_| anyhow!("Failed to initialize AEAD key"))?;
    let key = LessSafeKey::new(unbound_key);

    let plaintext = key
        .open_in_place(
            Nonce::assume_unique_for_key(nonce_bytes),
            Aad::from(SERVER_CONFIG_AAD),
            &mut in_out,
        )
        .map_err(|_| anyhow!("Incorrect security password or corrupted config"))?;

    String::from_utf8(plaintext.to_vec())
        .map_err(|e| anyhow!("Decrypted config is not valid UTF-8: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn derive_channel_keys_is_deterministic_and_isolated() {
        let a1 = derive_channel_keys("home-private", "s3cr3t");
        let a2 = derive_channel_keys("home-private", "s3cr3t");
        let diff_pw = derive_channel_keys("home-private", "other-pw");
        let diff_ch = derive_channel_keys("friend-room", "s3cr3t");

        assert_eq!(a1, a2);
        assert_ne!(a1.auth_token, diff_pw.auth_token);
        assert_ne!(a1.e2e_key, diff_pw.e2e_key);
        assert_ne!(a1.auth_token, diff_ch.auth_token);
        assert_ne!(a1.e2e_key, diff_ch.e2e_key);
        assert_ne!(base64::decode(&a1.auth_token).unwrap().as_slice(), &a1.e2e_key);
    }

    #[test]
    fn encrypt_decrypt_round_trip_unicode() {
        let keys = derive_channel_keys("my-channel", "hunter2");
        let message = "Hello Rmsend! 你好，世界 🚀\nLine 2";
        let (nonce, ciphertext) = encrypt_channel_text(&keys.e2e_key, "my-channel", message).unwrap();

        assert_ne!(ciphertext, message);
        let decrypted = decrypt_channel_text(&keys.e2e_key, "my-channel", &nonce, &ciphertext).unwrap();
        assert_eq!(decrypted, message);
    }

    #[test]
    fn decrypt_fails_on_wrong_key_wrong_channel_or_tampered_ciphertext() {
        let keys = derive_channel_keys("ch-1", "pw-1");
        let other_keys = derive_channel_keys("ch-1", "pw-2");
        let (nonce, ciphertext) = encrypt_channel_text(&keys.e2e_key, "ch-1", "secret").unwrap();

        assert!(decrypt_channel_text(&other_keys.e2e_key, "ch-1", &nonce, &ciphertext).is_err());
        assert!(decrypt_channel_text(&keys.e2e_key, "ch-2", &nonce, &ciphertext).is_err());

        let mut raw = base64::decode(&ciphertext).unwrap();
        raw[0] ^= 0xff;
        let tampered = base64::encode(&raw);
        assert!(decrypt_channel_text(&keys.e2e_key, "ch-1", &nonce, &tampered).is_err());
    }

    #[test]
    fn channel_ticket_is_scoped_and_constant_time_verified() {
        let tkt_a = derive_channel_ticket("admin-token-123", "room-a");
        assert!(tkt_a.starts_with(CHANNEL_TICKET_PREFIX));
        assert!(verify_channel_ticket("admin-token-123", "room-a", &tkt_a));
        assert!(!verify_channel_ticket("admin-token-123", "room-b", &tkt_a));
        assert!(!verify_channel_ticket("wrong-token", "room-a", &tkt_a));
        assert!(!verify_channel_ticket("admin-token-123", "room-a", "admin-token-123"));
    }

    #[test]
    fn server_config_encrypt_decrypt_round_trip() {
        let payload = r#"{"serverUrl":"wss://example.com/v1/ws","serverToken":"tok"}"#;
        let encrypted = encrypt_server_config("my-pass-123", payload).unwrap();
        assert!(!encrypted.contains("example.com"));
        let decrypted = decrypt_server_config("my-pass-123", &encrypted).unwrap();
        assert_eq!(decrypted, payload);
        assert!(decrypt_server_config("wrong-pass", &encrypted).is_err());
        assert!(encrypt_server_config("", payload).is_err());
    }
}
