use crate::api::cancel::RsCancellationToken;
use crate::frb_generated::StreamSink;

pub fn verify_cert(cert: String, public_key: String) -> anyhow::Result<()> {
    localsend::crypto::cert::verify_cert_from_pem(cert, Some(&public_key))
}

pub fn generate_key_pair() -> anyhow::Result<KeyPair> {
    let signing_key = localsend::crypto::token::generate_key();
    let private_key = localsend::crypto::token::export_private_key(&signing_key)?;
    let public_key = localsend::crypto::token::export_public_key(&signing_key)?;

    Ok(KeyPair {
        private_key: private_key.to_string(),
        public_key,
    })
}

pub struct KeyPair {
    pub private_key: String,
    pub public_key: String,
}

/// Signs arbitrary bytes with an Ed25519 PKCS#8 PEM private key. Returns raw 64-byte signature.
pub fn sign_message(private_key: String, message: Vec<u8>) -> anyhow::Result<Vec<u8>> {
    localsend::crypto::token::sign_message(&private_key, &message)
}

/// Verifies a raw Ed25519 signature over `message` using an SPKI PEM public key.
pub fn verify_message(public_key: String, message: Vec<u8>, signature: Vec<u8>) -> anyhow::Result<bool> {
    localsend::crypto::token::verify_message(&public_key, &message, &signature)
}

/// Generates a new device identity: an RSA-2048 key pair and a self-signed
/// certificate whose SHA-256 fingerprint identifies the device.
pub fn generate_security_context() -> anyhow::Result<SecurityContext> {
    let cert = localsend::crypto::cert::generate_self_signed()?;

    Ok(SecurityContext {
        private_key: cert.private_key_pem,
        public_key: cert.public_key_pem,
        certificate: cert.certificate_pem,
        certificate_hash: cert.fingerprint,
    })
}

pub struct SecurityContext {
    pub private_key: String,
    pub public_key: String,
    pub certificate: String,
    pub certificate_hash: String,
}

/// An event emitted while a file is being hashed by [hash_file].
#[derive(Clone)]
pub enum RsHashFileEvent {
    /// Cumulative number of bytes hashed so far.
    /// Throttled, so not every hashed chunk is reported.
    Progress { bytes: u64 },

    /// Hashing has finished; [hash] is the checksum, encoded as lowercase hex.
    /// Always the last event of the stream.
    Done { hash: String },
}

/// Computes the SHA-256 checksum of a file, reported as the final
/// [RsHashFileEvent::Done] event of the returned stream.
///
/// The file is read chunk by chunk, so it is never fully loaded into memory.
/// Cancelling [cancel_token] aborts the read, so hashing a large file does not
/// have to be waited out.
///
/// Failures (including cancellation) are emitted as errors on the stream:
/// flutter_rust_bridge discards the returned `Result` of functions taking a
/// [StreamSink], so a returned error would become an uncaught async error
/// killing the calling isolate.
///
/// Exactly one content source must be provided:
/// a [path] to a regular file, a [file_descriptor] (Android only), or [bytes]
/// for a file that only lives in memory.
pub async fn hash_file(
    sink: StreamSink<RsHashFileEvent>,
    path: Option<String>,
    file_descriptor: Option<i32>,
    bytes: Option<Vec<u8>>,
    cancel_token: &RsCancellationToken,
) {
    let result = async {
        let content = match (path, file_descriptor, bytes) {
            (Some(path), None, None) => localsend::model::transfer::FileContent::Path(path.into()),
            (None, Some(file_descriptor), None) => {
                #[cfg(target_os = "android")]
                {
                    localsend::model::transfer::FileContent::Fd(file_descriptor)
                }
                #[cfg(not(target_os = "android"))]
                {
                    let _ = file_descriptor;
                    anyhow::bail!("File descriptors are only supported on Android");
                }
            }
            (None, None, Some(bytes)) => {
                let hash = localsend::crypto::hash::sha256_hex(&bytes);
                let _ = sink.add(RsHashFileEvent::Done { hash });
                return Ok(());
            }
            _ => anyhow::bail!("Exactly one content source must be provided"),
        };

        // Progress events with throttling
        let last_emit = std::cell::Cell::new(None::<std::time::Instant>);
        let progress = {
            let sink = sink.clone();
            move |hashed| {
                let now = std::time::Instant::now();
                if let Some(last) = last_emit.get() {
                    if now.duration_since(last) < std::time::Duration::from_millis(20) {
                        return;
                    }
                }
                last_emit.set(Some(now));
                let _ = sink.add(RsHashFileEvent::Progress { bytes: hashed });
            }
        };

        let hash =
            localsend::crypto::hash::sha256_file_content(content, &cancel_token.inner, progress)
                .await?;
        let _ = sink.add(RsHashFileEvent::Done { hash });
        Ok(())
    }
    .await;

    if let Err(err) = result {
        let _ = sink.add_error(err);
    }
}

/// Channel authentication token and E2E encryption key derived from a channel ID + password.
pub struct RsChannelKeys {
    pub auth_token: String,
    pub e2e_key: Vec<u8>,
}

/// ChaCha20-Poly1305 encrypted text payload produced for a signaling channel.
pub struct RsEncryptedText {
    pub nonce: String,
    pub payload: String,
}

/// Derives independent authentication and end-to-end encryption keys for a channel.
pub fn derive_channel_keys(channel_id: String, password: String) -> RsChannelKeys {
    let keys = localsend::crypto::channel::derive_channel_keys(&channel_id, &password);
    RsChannelKeys {
        auth_token: keys.auth_token,
        e2e_key: keys.e2e_key.to_vec(),
    }
}

/// Encrypts UTF-8 text with the 32-byte channel E2E key bound to `channel_id`.
pub fn encrypt_channel_text(
    e2e_key: Vec<u8>,
    channel_id: String,
    plaintext: String,
) -> anyhow::Result<RsEncryptedText> {
    let key: [u8; 32] = e2e_key
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid channel E2E key length (expected 32 bytes)"))?;
    let (nonce, payload) =
        localsend::crypto::channel::encrypt_channel_text(&key, &channel_id, &plaintext)?;
    Ok(RsEncryptedText { nonce, payload })
}

/// Decrypts a channel text payload with the 32-byte channel E2E key bound to `channel_id`.
pub fn decrypt_channel_text(
    e2e_key: Vec<u8>,
    channel_id: String,
    nonce: String,
    payload: String,
) -> anyhow::Result<String> {
    let key: [u8; 32] = e2e_key
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid channel E2E key length (expected 32 bytes)"))?;
    localsend::crypto::channel::decrypt_channel_text(&key, &channel_id, &nonce, &payload)
}

/// Derives a scoped single-channel guest ticket from a server access token.
pub fn derive_channel_ticket(server_token: String, channel_id: String) -> String {
    localsend::crypto::channel::derive_channel_ticket(&server_token, &channel_id)
}

/// Encrypts a server profile JSON payload using a user-chosen security password.
pub fn encrypt_server_config(password: String, plaintext: String) -> anyhow::Result<String> {
    localsend::crypto::channel::encrypt_server_config(&password, &plaintext)
}

/// Decrypts an encrypted server profile JSON payload produced by [encrypt_server_config].
pub fn decrypt_server_config(password: String, encoded: String) -> anyhow::Result<String> {
    localsend::crypto::channel::decrypt_server_config(&password, &encoded)
}

/// Encrypts a binary streaming relay chunk with ChaCha20-Poly1305.
pub fn encrypt_relay_chunk(
    key: Vec<u8>,
    nonce_prefix: Vec<u8>,
    chunk_index: u64,
    aad: String,
    plaintext: Vec<u8>,
) -> anyhow::Result<Vec<u8>> {
    let key_arr: [u8; 32] = key
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid relay key length (expected 32 bytes)"))?;
    let prefix_arr: [u8; 4] = nonce_prefix
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid nonce prefix length (expected 4 bytes)"))?;
    localsend::crypto::channel::encrypt_relay_chunk(
        &key_arr,
        &prefix_arr,
        chunk_index,
        &aad,
        &plaintext,
    )
}

/// Encrypts 1..N consecutive 256 KiB blocks of `plaintext` into wire-ready
/// binary relay frames (`[u32 big-endian ciphertext length][ciphertext + tag]`).
///
/// `firstChunkIndex` is the chunk index of the first block. The returned bytes
/// can be written to the relay request as-is; batching cuts Dart<->Rust calls
/// by up to four times compared with [encrypt_relay_chunk] while keeping the
/// wire format identical. Empty plaintext returns an empty buffer.
pub fn encrypt_relay_frames(
    key: Vec<u8>,
    nonce_prefix: Vec<u8>,
    first_chunk_index: u64,
    aad: String,
    plaintext: Vec<u8>,
) -> anyhow::Result<Vec<u8>> {
    let key_arr: [u8; 32] = key
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid relay key length (expected 32 bytes)"))?;
    let prefix_arr: [u8; 4] = nonce_prefix
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid nonce prefix length (expected 4 bytes)"))?;
    localsend::crypto::channel::encrypt_relay_frames(
        &key_arr,
        &prefix_arr,
        first_chunk_index,
        &aad,
        &plaintext,
    )
}

/// Decrypts a binary streaming relay chunk produced by [encrypt_relay_chunk].
pub fn decrypt_relay_chunk(
    key: Vec<u8>,
    nonce_prefix: Vec<u8>,
    chunk_index: u64,
    aad: String,
    ciphertext: Vec<u8>,
) -> anyhow::Result<Vec<u8>> {
    let key_arr: [u8; 32] = key
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid relay key length (expected 32 bytes)"))?;
    let prefix_arr: [u8; 4] = nonce_prefix
        .try_into()
        .map_err(|_| anyhow::anyhow!("Invalid nonce prefix length (expected 4 bytes)"))?;
    localsend::crypto::channel::decrypt_relay_chunk(
        &key_arr,
        &prefix_arr,
        chunk_index,
        &aad,
        &ciphertext,
    )
}
