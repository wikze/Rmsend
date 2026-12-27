use crate::util::base64;
use anyhow::{anyhow, Result};
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, CHACHA20_POLY1305};
use ring::hkdf;
use ring::pbkdf2;
use ring::rand::{SecureRandom, SystemRandom};
use std::num::NonZeroU32;

const PBKDF2_ITERATIONS: u32 = 100_000;
const NONCE_LEN: usize = 12;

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
}
