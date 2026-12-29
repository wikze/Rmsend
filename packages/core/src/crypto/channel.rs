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

/// Reusable ChaCha20-Poly1305 context for binary relay chunks.
///
/// Build once per transfer and reuse it for every chunk, so the AEAD key is
/// initialized only once instead of once per 256 KiB block.
pub struct RelayCipher {
    key: LessSafeKey,
}

impl RelayCipher {
    pub fn new(key: &[u8; 32]) -> Result<Self> {
        let unbound_key = UnboundKey::new(&CHACHA20_POLY1305, key)
            .map_err(|_| anyhow!("Failed to initialize AEAD key"))?;
        Ok(Self {
            key: LessSafeKey::new(unbound_key),
        })
    }

    /// The 12-byte nonce is `nonce_prefix[0..4] || chunk_index.to_be_bytes()[0..8]`,
    /// giving every chunk in a transfer a unique nonce.
    fn nonce(nonce_prefix: &[u8; 4], chunk_index: u64) -> Nonce {
        let mut nonce_bytes = [0u8; NONCE_LEN];
        nonce_bytes[..4].copy_from_slice(nonce_prefix);
        nonce_bytes[4..12].copy_from_slice(&chunk_index.to_be_bytes());
        Nonce::assume_unique_for_key(nonce_bytes)
    }

    /// Encrypts one chunk, binding `aad` and the chunk index as associated data.
    pub fn seal(
        &self,
        nonce_prefix: &[u8; 4],
        chunk_index: u64,
        aad: &str,
        plaintext: &[u8],
    ) -> Result<Vec<u8>> {
        let full_aad = format!("{aad}:{chunk_index}");
        let mut in_out = Vec::with_capacity(plaintext.len() + CHACHA20_POLY1305.tag_len());
        in_out.extend_from_slice(plaintext);
        self.key
            .seal_in_place_append_tag(
                Self::nonce(nonce_prefix, chunk_index),
                Aad::from(full_aad.as_bytes()),
                &mut in_out,
            )
            .map_err(|_| anyhow!("Failed to encrypt relay chunk"))?;
        Ok(in_out)
    }

    /// Decrypts one chunk produced by [`Self::seal`], authenticating `aad` and
    /// the chunk index. The result reuses the ciphertext allocation in place.
    pub fn open(
        &self,
        nonce_prefix: &[u8; 4],
        chunk_index: u64,
        aad: &str,
        ciphertext: &[u8],
    ) -> Result<Vec<u8>> {
        if ciphertext.len() < CHACHA20_POLY1305.tag_len() {
            return Err(anyhow!("Failed to decrypt relay chunk"));
        }
        let full_aad = format!("{aad}:{chunk_index}");
        let mut in_out = Vec::with_capacity(ciphertext.len());
        in_out.extend_from_slice(ciphertext);
        let plaintext_len = {
            let plaintext = self
                .key
                .open_in_place(
                    Self::nonce(nonce_prefix, chunk_index),
                    Aad::from(full_aad.as_bytes()),
                    &mut in_out,
                )
                .map_err(|_| anyhow!("Failed to decrypt relay chunk"))?;
            plaintext.len()
        };
        in_out.truncate(plaintext_len);
        Ok(in_out)
    }
}

/// Encrypts a binary streaming relay chunk using ChaCha20-Poly1305.
///
/// The 12-byte nonce is `nonce_prefix[0..4] || chunk_index.to_be_bytes()[0..8]`,
/// ensuring every chunk in a transfer has a unique nonce while remaining strictly
/// ordered and tamper-evident via `aad`.
///
/// Convenience wrapper around [`RelayCipher::seal`] for one-off calls. Loops
/// should reuse a [`RelayCipher`] instead.
pub fn encrypt_relay_chunk(
    key: &[u8; 32],
    nonce_prefix: &[u8; 4],
    chunk_index: u64,
    aad: &str,
    plaintext: &[u8],
) -> Result<Vec<u8>> {
    RelayCipher::new(key)?.seal(nonce_prefix, chunk_index, aad, plaintext)
}

/// Decrypts a binary streaming relay chunk produced by [`encrypt_relay_chunk`].
pub fn decrypt_relay_chunk(
    key: &[u8; 32],
    nonce_prefix: &[u8; 4],
    chunk_index: u64,
    aad: &str,
    ciphertext: &[u8],
) -> Result<Vec<u8>> {
    RelayCipher::new(key)?.open(nonce_prefix, chunk_index, aad, ciphertext)
}

/// Plaintext bytes per relay chunk in the encrypted binary relay protocol.
pub const RELAY_CHUNK_PLAINTEXT_SIZE: usize = 256 * 1024;

/// Encrypts all 256 KiB blocks of `plaintext` in one call and returns
/// wire-ready frames: repeated `[u32 big-endian ciphertext length][ciphertext + 16 B tag]`.
///
/// `first_chunk_index` is the chunk index of the first block; every following
/// block increments it by one. An empty `plaintext` produces no frames (the
/// caller still sends the trailing zero-length EOF frame). Batching lets a
/// 1 MiB application write cross FFI once instead of four times while keeping
/// the on-wire format byte-identical to individual [`encrypt_relay_chunk`] calls.
pub fn encrypt_relay_frames(
    key: &[u8; 32],
    nonce_prefix: &[u8; 4],
    first_chunk_index: u64,
    aad: &str,
    plaintext: &[u8],
) -> Result<Vec<u8>> {
    let cipher = RelayCipher::new(key)?;
    let frame_count = plaintext.len().div_ceil(RELAY_CHUNK_PLAINTEXT_SIZE);
    let mut out =
        Vec::with_capacity(plaintext.len() + frame_count * (4 + CHACHA20_POLY1305.tag_len()));
    for (offset, chunk) in plaintext.chunks(RELAY_CHUNK_PLAINTEXT_SIZE).enumerate() {
        let chunk_index = first_chunk_index
            .checked_add(offset as u64)
            .ok_or_else(|| anyhow!("Relay chunk index overflow"))?;
        let sealed = cipher.seal(nonce_prefix, chunk_index, aad, chunk)?;
        let frame_len =
            u32::try_from(sealed.len()).map_err(|_| anyhow!("Relay frame too large"))?;
        out.extend_from_slice(&frame_len.to_be_bytes());
        out.extend_from_slice(&sealed);
    }
    Ok(out)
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
        assert_ne!(
            base64::decode(&a1.auth_token).unwrap().as_slice(),
            &a1.e2e_key
        );
    }

    #[test]
    fn encrypt_decrypt_round_trip_unicode() {
        let keys = derive_channel_keys("my-channel", "hunter2");
        let message = "Hello Rmsend! 你好，世界 🚀\nLine 2";
        let (nonce, ciphertext) =
            encrypt_channel_text(&keys.e2e_key, "my-channel", message).unwrap();

        assert_ne!(ciphertext, message);
        let decrypted =
            decrypt_channel_text(&keys.e2e_key, "my-channel", &nonce, &ciphertext).unwrap();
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
        assert!(!verify_channel_ticket(
            "admin-token-123",
            "room-a",
            "admin-token-123"
        ));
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

    #[test]
    fn relay_chunk_encrypt_decrypt_round_trip_and_tamper_checks() {
        let key = [7u8; 32];
        let prefix = [1u8, 2, 3, 4];
        let data = b"hello binary relay stream!";
        let sealed = encrypt_relay_chunk(&key, &prefix, 42, "tid-1_0", data).unwrap();
        assert_ne!(sealed.as_slice(), data);

        let opened = decrypt_relay_chunk(&key, &prefix, 42, "tid-1_0", &sealed).unwrap();
        assert_eq!(opened.as_slice(), data);

        // Wrong index, wrong AAD, or tampered byte must fail.
        assert!(decrypt_relay_chunk(&key, &prefix, 43, "tid-1_0", &sealed).is_err());
        assert!(decrypt_relay_chunk(&key, &prefix, 42, "tid-1_1", &sealed).is_err());
        let mut tampered = sealed.clone();
        tampered[0] ^= 0x01;
        assert!(decrypt_relay_chunk(&key, &prefix, 42, "tid-1_0", &tampered).is_err());
    }

    #[test]
    fn relay_cipher_reuses_one_key_across_many_chunks() {
        let key = [9u8; 32];
        let prefix = [9u8, 8, 7, 6];
        let cipher = RelayCipher::new(&key).unwrap();
        let chunk = vec![0xABu8; 256 * 1024];

        for index in 0..8u64 {
            let sealed = cipher.seal(&prefix, index, "tid_0", &chunk).unwrap();
            assert_eq!(sealed.len(), chunk.len() + CHACHA20_POLY1305.tag_len());
            // A reused context must produce byte-identical output to the
            // one-off helper (same nonce / AAD / key derivation).
            assert_eq!(
                sealed,
                encrypt_relay_chunk(&key, &prefix, index, "tid_0", &chunk).unwrap()
            );

            let opened = cipher.open(&prefix, index, "tid_0", &sealed).unwrap();
            assert_eq!(opened, chunk);

            // Reordering or cross-AAD reuse must fail authentication.
            assert!(cipher.open(&prefix, index + 1, "tid_0", &sealed).is_err());
            assert!(cipher.open(&prefix, index, "tid_1", &sealed).is_err());
        }

        // Truncated ciphertext shorter than the tag is rejected without panic.
        assert!(cipher.open(&prefix, 0, "tid_0", &[0u8; 15]).is_err());
    }

    #[test]
    fn relay_frames_batch_matches_individual_chunk_frames() {
        let key = [5u8; 32];
        let prefix = [4u8, 3, 2, 1];
        let chunk = RELAY_CHUNK_PLAINTEXT_SIZE;
        // Two full chunks plus a short tail: covers index increment and a
        // partial final chunk.
        let plaintext: Vec<u8> = (0..chunk * 2 + 12_345)
            .map(|i| ((i * 13 + 7) % 251) as u8)
            .collect();
        let first_index = 7u64;
        let wire = encrypt_relay_frames(&key, &prefix, first_index, "tid_0", &plaintext).unwrap();
        assert_eq!(wire.len(), plaintext.len() + 3 * (4 + 16));

        // Byte-identical to three one-off frames with consecutive indices.
        let mut expected = Vec::new();
        for (offset, part) in plaintext.chunks(chunk).enumerate() {
            let sealed =
                encrypt_relay_chunk(&key, &prefix, first_index + offset as u64, "tid_0", part)
                    .unwrap();
            expected.extend_from_slice(&(sealed.len() as u32).to_be_bytes());
            expected.extend_from_slice(&sealed);
        }
        assert_eq!(wire, expected);

        // Parse the wire frames and decrypt them back with the receiver path.
        let cipher = RelayCipher::new(&key).unwrap();
        let mut position = 0usize;
        let mut rebuilt = Vec::new();
        for offset in 0..3u64 {
            let len = u32::from_be_bytes(wire[position..position + 4].try_into().unwrap()) as usize;
            position += 4;
            let sealed = &wire[position..position + len];
            position += len;
            rebuilt.extend(
                cipher
                    .open(&prefix, first_index + offset, "tid_0", sealed)
                    .unwrap(),
            );
        }
        assert_eq!(position, wire.len());
        assert_eq!(rebuilt, plaintext);

        // A single short block only consumes one chunk index; empty input
        // yields no frames (EOF sentinel is the caller's responsibility).
        let one = encrypt_relay_frames(&key, &prefix, 0, "tid_0", b"short").unwrap();
        assert_eq!(one.len(), 4 + 5 + 16);
        assert!(encrypt_relay_frames(&key, &prefix, 0, "tid_0", &[])
            .unwrap()
            .is_empty());
        // Wrong AAD / starting index is rejected on open.
        assert!(cipher
            .open(&prefix, first_index + 1, "tid_0", &wire[4..4 + chunk + 16])
            .is_err());
        assert!(cipher
            .open(&prefix, first_index, "tid_1", &wire[4..4 + chunk + 16])
            .is_err());
        // Overflowing the 64-bit chunk counter is an error, not a wrap-around.
        assert!(
            encrypt_relay_frames(&key, &prefix, u64::MAX, "tid_0", &plaintext[..chunk * 2])
                .is_err()
        );
    }
}
