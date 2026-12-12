use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM};
use ring::agreement::{agree_ephemeral, EphemeralPrivateKey, UnparsedPublicKey, X25519};
use ring::hkdf::{Salt, HKDF_SHA256};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;
use zeroize::Zeroize;

const THDIAG_MAGIC_HEADER: &[u8; 8] = b"THDIAG02";
const THDIAG_AAD: &[u8] = b"tianhe-v360-x25519-diagnostic-v2";
const THDIAG_HKDF_SALT: &[u8] = b"tianhe-thdiag-hkdf-salt-2026";

/// Returns the compile-time XOR-obfuscated 32-byte Support X25519 Public Key (`obfstr!`).
/// Ensures zero plaintext hex strings appear in compiled binaries.
pub fn default_support_x25519_pubkey() -> Result<[u8; 32], String> {
    let mut out = [0u8; 32];
    obfstr::obfstr! {
        let hex_str = "e8c4925ec10d52b795502771c2b3bc209db69a33c3f402b8f42172fabb68393e";
    }
    let bytes = hex_str.as_bytes();
    if bytes.len() != 64 {
        return Err("Invalid pubkey hex length".to_string());
    }
    for i in 0..32 {
        let pair = &hex_str[i * 2..i * 2 + 2];
        out[i] = u8::from_str_radix(pair, 16)
            .map_err(|e| format!("Invalid pubkey hex: {}", e))?;
    }
    Ok(out)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiagnosticExportResult {
    pub path: String,
    pub bytes: usize,
}

struct Aes256KeyLen;
impl ring::hkdf::KeyType for Aes256KeyLen {
    fn len(&self) -> usize {
        32
    }
}

fn is_url_delim(c: char) -> bool {
    c.is_whitespace() || matches!(c, ',' | ';' | '"' | '\'' | '<' | '>' | ')')
}

fn is_ipv4_char(c: char) -> bool {
    c.is_ascii_digit() || c == '.' || c == ':'
}

fn try_parse_ipv4_prefix(s: &str) -> Option<usize> {
    let mut parts = 0usize;
    let mut cur_val = 0u32;
    let mut cur_digits = 0usize;
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if b.is_ascii_digit() {
            cur_val = cur_val * 10 + (b - b'0') as u32;
            cur_digits += 1;
            if cur_digits > 3 || cur_val > 255 {
                return None;
            }
            i += 1;
        } else if b == b'.' {
            if cur_digits == 0 || parts >= 3 {
                return None;
            }
            parts += 1;
            cur_val = 0;
            cur_digits = 0;
            i += 1;
        } else {
            break;
        }
    }
    if parts == 3 && cur_digits > 0 {
        let mut end_idx = i;
        if i < bytes.len() && bytes[i] == b':' {
            let mut j = i + 1;
            let mut port_digits = 0;
            while j < bytes.len() && bytes[j].is_ascii_digit() && port_digits < 5 {
                j += 1;
                port_digits += 1;
            }
            if port_digits > 0 {
                end_idx = j;
            }
        }
        if end_idx < bytes.len() && is_ipv4_char(bytes[end_idx] as char) && bytes[end_idx] != b':' {
            return None;
        }
        return Some(end_idx);
    }
    None
}

fn is_uuid_at(bytes: &[u8], idx: usize) -> bool {
    if idx + 36 > bytes.len() {
        return false;
    }
    for (offset, b) in bytes[idx..idx + 36].iter().enumerate() {
        if matches!(offset, 8 | 13 | 18 | 23) {
            if *b != b'-' {
                return false;
            }
        } else if !b.is_ascii_hexdigit() {
            return false;
        }
    }
    true
}

/// Zero-Plaintext Log Scrubber: strips URIs, JWTs, UUIDs, key-value secrets, and IPv4 endpoints
/// BEFORE serialization/encryption. Pure-Rust with zero extra regex dependencies.
pub fn scrub_sensitive_log(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;

    while !rest.is_empty() {
        let lower_prefix: String = rest.chars().take(16).collect::<String>().to_ascii_lowercase();
        let uri_schemes = [
            "https://", "http://", "wss://", "ws://", "socks5://", "socks://",
            "vmess://", "vless://", "trojan://", "ss://", "ssr://",
            "hysteria2://", "hysteria://", "tuic://", "anytls://",
        ];
        if uri_schemes.iter().any(|p| lower_prefix.starts_with(p)) {
            let len = rest
                .char_indices()
                .find(|(_, c)| is_url_delim(*c))
                .map(|(i, _)| i)
                .unwrap_or(rest.len());
            out.push_str("[REDACTED_URI]");
            rest = &rest[len..];
            continue;
        }

        if rest.starts_with("eyJ") {
            let token_len = rest
                .char_indices()
                .find(|(_, c)| !(c.is_ascii_alphanumeric() || *c == '_' || *c == '-' || *c == '.'))
                .map(|(i, _)| i)
                .unwrap_or(rest.len());
            let candidate = &rest[..token_len];
            if candidate.matches('.').count() >= 2 && candidate.len() >= 20 {
                out.push_str("[REDACTED_JWT]");
                rest = &rest[token_len..];
                continue;
            }
        }

        if rest.is_ascii() && is_uuid_at(rest.as_bytes(), 0) {
            out.push_str("[REDACTED_UUID]");
            rest = &rest[36..];
            continue;
        }

        let kv_prefixes = [
            "auth_data=", "auth_data:", "authorization=", "authorization:",
            "password=", "password:", "secret=", "secret:",
            "token=", "token:", "uuid=", "uuid:", "bearer ",
        ];
        if let Some(matched) = kv_prefixes.iter().find(|k| lower_prefix.starts_with(*k)) {
            let mut val_start = matched.len();
            let after = &rest[val_start..];
            let ws_skip = after.len() - after.trim_start_matches([' ', '"', '\''].as_ref()).len();
            val_start += ws_skip;
            let val_len = rest[val_start..]
                .char_indices()
                .find(|(_, c)| c.is_whitespace() || matches!(c, '&' | ';' | ',' | ')' | '"' | '\'' | '}'))
                .map(|(i, _)| i)
                .unwrap_or(rest.len() - val_start);
            out.push_str(&rest[..val_start]);
            out.push_str("[REDACTED]");
            rest = &rest[val_start + val_len..];
            continue;
        }

        if rest.as_bytes().first().map(|b| b.is_ascii_digit()).unwrap_or(false) {
            if let Some(ip_len) = try_parse_ipv4_prefix(rest) {
                out.push_str("[REDACTED_IP]");
                rest = &rest[ip_len..];
                continue;
            }
        }

        if let Some(ch) = rest.chars().next() {
            out.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }

    out
}

fn scrub_json_value(v: &mut serde_json::Value) {
    match v {
        serde_json::Value::String(s) => {
            *s = scrub_sensitive_log(s);
        }
        serde_json::Value::Array(arr) => {
            for item in arr.iter_mut() {
                scrub_json_value(item);
            }
        }
        serde_json::Value::Object(map) => {
            for (k, val) in map.iter_mut() {
                let kl = k.to_ascii_lowercase();
                if matches!(
                    kl.as_str(),
                    "token" | "auth_data" | "authorization" | "password" | "secret" | "controller_secret" | "subscribe_url" | "uuid"
                ) {
                    *val = serde_json::Value::String("[REDACTED]".to_string());
                } else {
                    scrub_json_value(val);
                }
            }
        }
        _ => {}
    }
}

fn derive_aes256_key(shared_secret: &[u8], eph_pub: &[u8; 32]) -> Result<[u8; 32], String> {
    let salt = Salt::new(HKDF_SHA256, THDIAG_HKDF_SALT);
    let prk = salt.extract(shared_secret);
    let info = [THDIAG_AAD, eph_pub.as_slice()];
    let okm = prk
        .expand(&info, Aes256KeyLen)
        .map_err(|_| "HKDF expand failed".to_string())?;
    let mut out = [0u8; 32];
    okm.fill(&mut out)
        .map_err(|_| "HKDF fill failed".to_string())?;
    Ok(out)
}

/// Client-side asymmetric sealing using Support's 32-byte X25519 Public Key.
/// Output is Base64(`"THDIAG02"[8B] || eph_pub[32B] || nonce[12B] || AES-GCM(payload||tag)`).
pub fn seal_diagnostic_json_with_pubkey(
    payload_json: &str,
    support_x25519_pubkey: &[u8; 32],
) -> Result<String, String> {
    let sanitized_bytes = if let Ok(mut parsed) = serde_json::from_str::<serde_json::Value>(payload_json) {
        scrub_json_value(&mut parsed);
        serde_json::to_vec(&parsed).map_err(|e| e.to_string())?
    } else {
        scrub_sensitive_log(payload_json).into_bytes()
    };

    let mut plain_buf = sanitized_bytes;
    let rng = SystemRandom::new();
    let eph_priv = EphemeralPrivateKey::generate(&X25519, &rng)
        .map_err(|_| "X25519 keygen failed".to_string())?;
    let eph_pub_val = eph_priv
        .compute_public_key()
        .map_err(|_| "X25519 pubkey failed".to_string())?;
    let mut eph_pub = [0u8; 32];
    eph_pub.copy_from_slice(eph_pub_val.as_ref());

    let peer_pub = UnparsedPublicKey::new(&X25519, support_x25519_pubkey);
    let mut aes_key = agree_ephemeral(eph_priv, &peer_pub, |shared| {
        derive_aes256_key(shared, &eph_pub)
    })
    .map_err(|_| "X25519 ECDH agreement failed".to_string())??;

    let mut nonce_bytes = [0u8; 12];
    rng.fill(&mut nonce_bytes)
        .map_err(|_| "RNG failure".to_string())?;

    let unbound = UnboundKey::new(&AES_256_GCM, &aes_key).map_err(|_| "Key error".to_string())?;
    aes_key.zeroize();
    let sealing_key = LessSafeKey::new(unbound);

    sealing_key
        .seal_in_place_append_tag(
            Nonce::assume_unique_for_key(nonce_bytes),
            Aad::from(THDIAG_AAD),
            &mut plain_buf,
        )
        .map_err(|_| "AES-GCM seal failed".to_string())?;

    let mut packet = Vec::with_capacity(8 + 32 + 12 + plain_buf.len());
    packet.extend_from_slice(THDIAG_MAGIC_HEADER);
    packet.extend_from_slice(&eph_pub);
    packet.extend_from_slice(&nonce_bytes);
    packet.extend_from_slice(&plain_buf);
    plain_buf.zeroize();

    Ok(BASE64.encode(&packet))
}

/// Scrubs and seals a JSON payload to `output_path` using Support's embedded X25519 pubkey.
pub fn export_thdiag_to_file(
    payload_json: &str,
    output_path: &str,
) -> Result<DiagnosticExportResult, String> {
    let pubkey = default_support_x25519_pubkey()?;
    let b64 = seal_diagnostic_json_with_pubkey(payload_json, &pubkey)?;
    let path = Path::new(output_path);
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("create_dir_all failed: {}", e))?;
        }
    }
    fs::write(path, b64.as_bytes()).map_err(|e| format!("write thdiag failed: {}", e))?;
    Ok(DiagnosticExportResult {
        path: output_path.to_string(),
        bytes: b64.len(),
    })
}

pub fn decrypt_thdiag_with_shared_secret(
    b64_bundle: &str,
    compute_shared_secret: impl FnOnce(&[u8; 32]) -> Result<[u8; 32], String>,
) -> Result<String, String> {
    let raw = BASE64
        .decode(b64_bundle.trim())
        .map_err(|e| format!("Base64 error: {}", e))?;
    if raw.len() < 8 + 32 + 12 + 16 {
        return Err("Bundle truncated".to_string());
    }
    if &raw[..8] != THDIAG_MAGIC_HEADER {
        return Err("Invalid THDIAG02 magic header".to_string());
    }

    let mut eph_pub = [0u8; 32];
    eph_pub.copy_from_slice(&raw[8..40]);
    let mut nonce_bytes = [0u8; 12];
    nonce_bytes.copy_from_slice(&raw[40..52]);
    let mut cipher_and_tag = raw[52..].to_vec();

    let mut shared = compute_shared_secret(&eph_pub)?;
    let mut aes_key = derive_aes256_key(&shared, &eph_pub)?;
    shared.zeroize();

    let unbound = UnboundKey::new(&AES_256_GCM, &aes_key).map_err(|_| "Key error".to_string())?;
    aes_key.zeroize();
    let opening_key = LessSafeKey::new(unbound);

    let plain = opening_key
        .open_in_place(
            Nonce::assume_unique_for_key(nonce_bytes),
            Aad::from(THDIAG_AAD),
            &mut cipher_and_tag,
        )
        .map_err(|_| "GCM authentication tag verification failed".to_string())?;

    String::from_utf8(plain.to_vec()).map_err(|e| format!("UTF-8 error: {}", e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_thdiag_x25519_asymmetric_envelope_and_scrubber() {
        let rng = SystemRandom::new();
        let support_priv = EphemeralPrivateKey::generate(&X25519, &rng).unwrap();
        let support_pub_val = support_priv.compute_public_key().unwrap();
        let mut support_pub = [0u8; 32];
        support_pub.copy_from_slice(support_pub_val.as_ref());

        let dirty_json = serde_json::json!({
            "client_version": "3.6.0+160",
            "platform": "android",
            "token": "top_secret_token_should_redact",
            "events": [
                "Race failed on https://8.219.196.216:8443/api/v1/client/subscribe?token=secret999",
                "Node trojan://my_pass@jp01.acc1688.com:443 uuid=550e8400-e29b-41d4-a716-446655440000",
                "Auth header eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJ1c2VyIjoxMjN9.sig12345",
                "Bearer secret_tok_123"
            ]
        })
        .to_string();

        let b64 = seal_diagnostic_json_with_pubkey(&dirty_json, &support_pub).unwrap();
        assert!(!b64.contains("8.219.196.216"));
        assert!(!b64.contains("top_secret_token"));

        let decoded_str = decrypt_thdiag_with_shared_secret(&b64, |eph_pub| {
            let peer = UnparsedPublicKey::new(&X25519, eph_pub);
            agree_ephemeral(support_priv, &peer, |shared| {
                let mut s = [0u8; 32];
                s.copy_from_slice(shared);
                Ok(s)
            })
            .map_err(|_| "ECDH failed".to_string())?
        })
        .unwrap();

        assert!(decoded_str.contains("3.6.0+160"));
        assert!(!decoded_str.contains("top_secret_token"));
        assert!(!decoded_str.contains("secret_tok_123"));
        assert!(!decoded_str.contains("8.219.196.216"));
        assert!(!decoded_str.contains("secret999"));
        assert!(!decoded_str.contains("550e8400-e29b-41d4-a716-446655440000"));
        assert!(!decoded_str.contains("eyJhbGci"));

        let default_pk = default_support_x25519_pubkey().unwrap();
        assert_eq!(default_pk.len(), 32);
    }
}
