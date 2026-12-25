//! Pairing, HMAC and PCM preface crypto matching the Android / iOS wire format.

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM, NONCE_LEN};
use ring::agreement::{agree_ephemeral, EphemeralPrivateKey, UnparsedPublicKey, X25519};
use ring::digest::{digest, SHA256};
use ring::hkdf::{Salt, HKDF_SHA256};
use ring::hmac;
use ring::rand::{SecureRandom, SystemRandom};

const PAIR_INFO_PREFIX: &[u8] = b"AirSIMPair/v1:";

#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum CryptoError {
    #[error("invalid pairing inputs")]
    InvalidInput,
    #[error("pairing authentication failed")]
    AuthenticationFailed,
    #[error("random unavailable")]
    RandomUnavailable,
}

pub fn base64url_encode(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

pub fn base64url_decode(value: &str) -> Result<Vec<u8>, CryptoError> {
    URL_SAFE_NO_PAD
        .decode(value.as_bytes())
        .or_else(|_| STANDARD.decode(value.as_bytes()))
        .map_err(|_| CryptoError::InvalidInput)
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex_lower(digest(&SHA256, bytes).as_ref())
}

fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

pub fn hmac_sha256(secret: &[u8], message: &[u8]) -> [u8; 32] {
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    let tag = hmac::sign(&key, message);
    let mut out = [0u8; 32];
    out.copy_from_slice(tag.as_ref());
    out
}

pub fn hmac_sha256_b64url(secret: &[u8], message: &str) -> String {
    base64url_encode(&hmac_sha256(secret, message.as_bytes()))
}

pub fn canonical_request(method: &str, path: &str, body: &[u8], timestamp: i64, nonce: &str) -> String {
    format!(
        "{}\n{}\n{}\n{}\n{}",
        method.to_ascii_uppercase(),
        path,
        sha256_hex(body),
        timestamp,
        nonce
    )
}

pub fn sign_request(
    secret: &[u8],
    method: &str,
    path: &str,
    body: &[u8],
    timestamp: i64,
    nonce: &str,
) -> String {
    hmac_sha256_b64url(secret, &canonical_request(method, path, body, timestamp, nonce))
}

pub fn verify_hmac(secret: &[u8], supplied: &str, canonical: &str) -> bool {
    let Ok(supplied_bytes) = base64url_decode(supplied) else {
        return false;
    };
    let key = hmac::Key::new(hmac::HMAC_SHA256, secret);
    hmac::verify(&key, canonical.as_bytes(), &supplied_bytes).is_ok()
}

pub fn health_proof(secret: &[u8], nonce: &str, agent_id: &str) -> String {
    hmac_sha256_b64url(secret, &format!("AIRSIM-HEALTH1\n{nonce}\n{agent_id}"))
}

pub fn verify_health(secret: &[u8], proof: &str, nonce: &str, agent_id: &str) -> bool {
    verify_hmac(secret, proof, &format!("AIRSIM-HEALTH1\n{nonce}\n{agent_id}"))
}

pub fn dial_proof(
    secret: &[u8],
    nonce: &str,
    operation_id: &str,
    android_id: &str,
    backend_id: &str,
) -> String {
    hmac_sha256_b64url(
        secret,
        &format!("AIRSIM-DIAL1\n{nonce}\n{operation_id}\n{android_id}\n{backend_id}"),
    )
}

pub fn verify_dial(
    secret: &[u8],
    proof: &str,
    nonce: &str,
    operation_id: &str,
    android_id: &str,
    backend_id: &str,
) -> bool {
    verify_hmac(
        secret,
        proof,
        &format!("AIRSIM-DIAL1\n{nonce}\n{operation_id}\n{android_id}\n{backend_id}"),
    )
}

pub fn direct_route_proof(
    secret: &[u8],
    session_id: &str,
    client_key: &str,
    agent_id: &str,
    control_port: u16,
    pcm_port: u16,
) -> String {
    hmac_sha256_b64url(
        secret,
        &format!("AIRSIM-DIRECT1\n{session_id}\n{client_key}\n{agent_id}\n{control_port}\n{pcm_port}"),
    )
}

pub fn verify_direct_route(
    secret: &[u8],
    proof: &str,
    session_id: &str,
    client_key: &str,
    agent_id: &str,
    control_port: u16,
    pcm_port: u16,
) -> bool {
    verify_hmac(
        secret,
        proof,
        &format!("AIRSIM-DIRECT1\n{session_id}\n{client_key}\n{agent_id}\n{control_port}\n{pcm_port}"),
    )
}

pub fn pcm_preface(secret: &[u8], timestamp: i64, nonce: &str) -> String {
    let signature = sign_request(secret, "PCM", "/v1/pcm", &[], timestamp, nonce);
    format!("AIRSIMVWL1 {timestamp} {nonce} {signature}\n")
}

fn valid_binding_id(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value.trim() == value
        && !value.chars().any(|c| c.is_control())
}

/// Call-scoped PCM preface used when Android advertises `call_scoped_pcm_version=2`.
/// Binding body is standard Base64; nonce and signature stay Base64URL.
pub fn pcm_call_preface(
    secret: &[u8],
    timestamp: i64,
    nonce: &str,
    agent_id: &str,
    backend_id: &str,
    android_id: &str,
) -> Result<String, CryptoError> {
    if !valid_binding_id(agent_id) || !valid_binding_id(backend_id) || !valid_binding_id(android_id) {
        return Err(CryptoError::InvalidInput);
    }
    let binding = format!("{agent_id}\n{backend_id}\n{android_id}");
    let signature = sign_request(secret, "PCM", "/v2/pcm/call", binding.as_bytes(), timestamp, nonce);
    let line = format!(
        "AIRSIMVWL2 {timestamp} {nonce} {signature} {}\n",
        STANDARD.encode(binding.as_bytes())
    );
    if line.len() > 1024 {
        return Err(CryptoError::InvalidInput);
    }
    Ok(line)
}

pub fn pairing_ack_message(
    session_id: &str,
    client_key: &str,
    agent_id: &str,
    registration: &[u8],
) -> String {
    format!(
        "AIRSIM-PAIR-ACK1\n{session_id}\n{client_key}\n{agent_id}\n{}",
        sha256_hex(registration)
    )
}

pub fn verify_pairing_ack(
    secret: &[u8],
    proof: &str,
    session_id: &str,
    client_key: &str,
    agent_id: &str,
    registration: &[u8],
) -> bool {
    verify_hmac(
        secret,
        proof,
        &pairing_ack_message(session_id, client_key, agent_id, registration),
    )
}

pub fn random_bytes(len: usize) -> Result<Vec<u8>, CryptoError> {
    let rng = SystemRandom::new();
    let mut out = vec![0u8; len];
    rng.fill(&mut out).map_err(|_| CryptoError::RandomUnavailable)?;
    Ok(out)
}

pub fn random_secret() -> Result<[u8; 32], CryptoError> {
    let bytes = random_bytes(32)?;
    let mut out = [0u8; 32];
    out.copy_from_slice(&bytes);
    Ok(out)
}

pub fn make_nonce() -> Result<String, CryptoError> {
    Ok(base64url_encode(&random_bytes(16)?))
}

/// Seal a pairing registration the way iOS `SamsungPairingCrypto.seal` does:
/// X25519 ECDH, HKDF-SHA256(salt=sessionID, info="AirSIMPair/v1:"+code),
/// AES-256-GCM with AAD=sessionID. Combined output is nonce||ciphertext||tag.
pub fn seal_registration(
    registration: &[u8],
    server_public: &[u8],
    session_id: &str,
    code: &str,
) -> Result<(Vec<u8>, Vec<u8>), CryptoError> {
    if server_public.len() != 32 || !code.chars().all(|c| c.is_ascii_digit()) || code.len() != 6 {
        return Err(CryptoError::InvalidInput);
    }
    let rng = SystemRandom::new();
    let private = EphemeralPrivateKey::generate(&X25519, &rng)
        .map_err(|_| CryptoError::RandomUnavailable)?;
    let public = private
        .compute_public_key()
        .map_err(|_| CryptoError::RandomUnavailable)?;
    let client_public = public.as_ref().to_vec();
    let peer = UnparsedPublicKey::new(&X25519, server_public);
    let sealed = agree_ephemeral(private, &peer, |shared| {
        derive_pairing_key(shared, session_id, code)
            .and_then(|key| aes_gcm_seal(&key, registration, session_id.as_bytes()))
    })
    .map_err(|_| CryptoError::AuthenticationFailed)??;
    Ok((client_public, sealed))
}

fn derive_pairing_key(shared: &[u8], session_id: &str, code: &str) -> Result<[u8; 32], CryptoError> {
    if shared.len() != 32 {
        return Err(CryptoError::InvalidInput);
    }
    let salt = Salt::new(HKDF_SHA256, session_id.as_bytes());
    let prk = salt.extract(shared);
    let mut info = PAIR_INFO_PREFIX.to_vec();
    info.extend_from_slice(code.as_bytes());
    struct Len32;
    impl ring::hkdf::KeyType for Len32 {
        fn len(&self) -> usize {
            32
        }
    }
    let info_refs: [&[u8]; 1] = [&info];
    let okm = prk
        .expand(&info_refs, Len32)
        .map_err(|_| CryptoError::AuthenticationFailed)?;
    let mut out = [0u8; 32];
    okm.fill(&mut out)
        .map_err(|_| CryptoError::AuthenticationFailed)?;
    Ok(out)
}

fn aes_gcm_seal(key: &[u8; 32], plaintext: &[u8], aad: &[u8]) -> Result<Vec<u8>, CryptoError> {
    let unbound = UnboundKey::new(&AES_256_GCM, key).map_err(|_| CryptoError::AuthenticationFailed)?;
    let sealing = LessSafeKey::new(unbound);
    let nonce_bytes = random_bytes(NONCE_LEN)?;
    let nonce = Nonce::try_assume_unique_for_key(&nonce_bytes).map_err(|_| CryptoError::RandomUnavailable)?;
    let mut in_out = plaintext.to_vec();
    sealing
        .seal_in_place_append_tag(nonce, Aad::from(aad), &mut in_out)
        .map_err(|_| CryptoError::AuthenticationFailed)?;
    let mut combined = nonce_bytes;
    combined.extend_from_slice(&in_out);
    Ok(combined)
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::engine::general_purpose::STANDARD;
    use base64::Engine;

    #[test]
    fn hmac_matches_android_fixture() {
        let secret = [
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d,
            0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b,
            0x1c, 0x1d, 0x1e, 0x1f,
        ];
        let canonical = canonical_request("GET", "/v1/health", &[], 1_789_090_000, "nonce-1");
        assert_eq!(
            canonical,
            "GET\n/v1/health\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\n1789090000\nnonce-1"
        );
        let signature = sign_request(&secret, "GET", "/v1/health", &[], 1_789_090_000, "nonce-1");
        assert_eq!(signature, "xyJYZyGVDVSARzo3dd9vM_luQBhKeneDd6vk2VWmIkE");
        let pcm_signature = sign_request(&secret, "PCM", "/v1/pcm", &[], 1_789_090_000, "nonce-1");
        let preface = pcm_preface(&secret, 1_789_090_000, "nonce-1");
        assert_eq!(
            preface,
            format!("AIRSIMVWL1 1789090000 nonce-1 {pcm_signature}\n")
        );
        assert!(verify_hmac(&secret, &signature, &canonical));
        assert!(verify_hmac(
            &secret,
            &pcm_signature,
            &canonical_request("PCM", "/v1/pcm", &[], 1_789_090_000, "nonce-1")
        ));
    }

    #[test]
    fn health_and_dial_proofs_round_trip() {
        let secret = [7u8; 32];
        let proof = health_proof(&secret, "abc", "agent-1");
        assert!(verify_health(&secret, &proof, "abc", "agent-1"));
        assert!(!verify_health(&secret, &proof, "zzz", "agent-1"));
        let dial = dial_proof(&secret, "n", "op", "and", "back");
        assert!(verify_dial(&secret, &dial, "n", "op", "and", "back"));
        let route = direct_route_proof(&secret, "sess", "ckey", "agent-1", 18080, 18081);
        assert!(verify_direct_route(
            &secret, &route, "sess", "ckey", "agent-1", 18080, 18081
        ));
        let ack = pairing_ack_message("sess", "ckey", "agent-1", b"{}");
        let proof = hmac_sha256_b64url(&secret, &ack);
        assert!(verify_pairing_ack(&secret, &proof, "sess", "ckey", "agent-1", b"{}"));
        assert!(!verify_pairing_ack(
            &secret, &proof, "sess", "ckey", "other", b"{}"
        ));
    }

    #[test]
    fn v2_pcm_preface_binds_call_identity() {
        let secret = [3u8; 32];
        let line = pcm_call_preface(&secret, 1_789_090_000, "nonce-1", "agent", "back", "and").unwrap();
        assert!(line.starts_with("AIRSIMVWL2 "));
        assert!(line.ends_with('\n'));
        assert!(line.len() <= 1024);
        let fields: Vec<&str> = line.trim_end().split(' ').collect();
        assert_eq!(fields.len(), 5);
        let body = STANDARD.decode(fields[4]).unwrap();
        assert_eq!(body, b"agent\nback\nand");
        assert!(pcm_call_preface(&secret, 1, "n", "bad\nid", "b", "c").is_err());
    }

    #[test]
    fn pairing_key_derivation_is_deterministic() {
        let shared = [9u8; 32];
        let a = derive_pairing_key(&shared, "session-1", "123456").unwrap();
        let b = derive_pairing_key(&shared, "session-1", "123456").unwrap();
        let c = derive_pairing_key(&shared, "session-1", "654321").unwrap();
        assert_eq!(a, b);
        assert_ne!(a, c);
    }

    #[test]
    fn seal_registration_rejects_bad_code() {
        let err = seal_registration(b"{}", &[1u8; 32], "s", "12").unwrap_err();
        assert_eq!(err, CryptoError::InvalidInput);
    }
}
