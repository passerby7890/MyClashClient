// rust_core/src/vault_crypto/mod.rs
use aes::cipher::{block_padding::Pkcs7, BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use obfstr::obfstr;
use ring::signature::{UnparsedPublicKey, ED25519};
use serde_json::Value;
use zeroize::Zeroize;

type Aes256CbcDec = cbc::Decryptor<aes::Aes256>;
type Aes256CbcEnc = cbc::Encryptor<aes::Aes256>;

pub struct VaultCrypto;

impl VaultCrypto {
    /// 最小可接受遠端配置版號（防降級攻擊地板水位）
    pub const MIN_CONFIG_REV: u64 = 1;

    /// 獲取編譯期打碎之 DoH 網域清單 (零明文常數，打碎於機器指令中)
    pub fn get_doh_endpoints() -> Vec<String> {
        vec![
            obfstr!("https://cloudflare-dns.com/dns-query").to_string(),
            obfstr!("https://dns.google/resolve").to_string(),
            obfstr!("https://doh.pub/dns-query").to_string(),
            obfstr!("https://dns.alidns.com/resolve").to_string(),
        ]
    }

    /// 獲取編譯期打碎之純 IP RFC 8484 Wireformat DoH 端點清單 (獨立 TLS IP-SAN 校驗與容錯)
    pub fn get_ip_doh_endpoints() -> Vec<String> {
        vec![
            obfstr!("https://223.5.5.5/dns-query").to_string(),
            obfstr!("https://223.6.6.6/dns-query").to_string(),
            obfstr!("https://1.12.12.12/dns-query").to_string(),
            obfstr!("https://120.53.53.53/dns-query").to_string(),
            obfstr!("https://1.1.1.1/dns-query").to_string(),
            obfstr!("https://8.8.8.8/dns-query").to_string(),
        ]
    }

    /// 獲取阿里雲 OSS 動態設定檔 URL
    pub fn get_oss_url() -> String {
        obfstr!("https://thjsq999.oss-ap-southeast-1.aliyuncs.com/web-config.json").to_string()
    }

    /// 獲取 R2 靜態簽章 Manifest 清單 URL
    pub fn get_r2_manifest_url() -> String {
        obfstr!("https://pkg.acc1688.com/manifest.json").to_string()
    }

    /// 獲取 DoH 查詢設定網域 (主域 / 異構暗黑備援 / 相容備援)
    pub fn get_config_domains() -> Vec<String> {
        vec![
            obfstr!("thjsqaes32.spsr86.cv").to_string(),
            obfstr!("cfg.0n21.com").to_string(),
            obfstr!("novaclash.spsr86.cv").to_string(),
        ]
    }

    /// 獲取預設 API 兜底主機清單 (L3 業務 API 域名優先 + 裸 IP 備援；L5 cfg.0n21.com 絕不混入 API 池)
    pub fn get_fallback_domains() -> Vec<String> {
        vec![
            obfstr!("https://minnsoft.com").to_string(),
            obfstr!("https://my.acc1688.com").to_string(),
            obfstr!("https://8.218.176.238:3389").to_string(),
            obfstr!("https://8.218.176.238:8443").to_string(),
            obfstr!("https://8.219.196.216:3389").to_string(),
            obfstr!("https://8.219.196.216:8443").to_string(),
        ]
    }

    /// 獲取本地核心防窺探 Secret
    pub fn get_core_secret() -> String {
        obfstr!("tianhe_sec_99a8b7c6d5e4").to_string()
    }

    /// 獲取 Ed25519 驗簽公鑰 (k1 線上發版公鑰 / k2 離線冷備公鑰，全程 obfstr! 混淆)
    pub fn get_ed25519_pubkey(kid: &str) -> Option<[u8; 32]> {
        let mut b64 = match kid.trim() {
            "k1" => obfstr!("HI2Y9xoWXvhTq+pSzNA+V+xar3YYP6jj1oexKggJvas=").to_string(),
            "k2" => obfstr!("OtJLCW0Fl7kIiI/rEpz4e17Qx/dmxxUxvjd4oFnMTw4=").to_string(),
            _ => return None,
        };
        let decoded = BASE64.decode(b64.trim()).ok()?;
        b64.zeroize();
        if decoded.len() != 32 {
            return None;
        }
        let mut out = [0u8; 32];
        out.copy_from_slice(&decoded);
        Some(out)
    }

    /// 嚴格依 RFC 8785 (JCS) 規範序列化並移除根層 sig/signature 欄位 (Schema 嚴禁浮點數)
    pub fn canonicalize_jcs_without_sig(val: &Value) -> Result<String, String> {
        if !val.is_object() {
            return Err("JCS 根節點必須為 JSON 物件".to_string());
        }
        let mut out = String::new();
        Self::write_jcs_value(val, true, &mut out)?;
        Ok(out)
    }

    fn write_jcs_value(val: &Value, is_root: bool, out: &mut String) -> Result<(), String> {
        match val {
            Value::Null => out.push_str("null"),
            Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Value::Number(n) => {
                if n.is_i64() || n.is_u64() {
                    out.push_str(&n.to_string());
                } else {
                    return Err("JCS Schema 嚴禁浮點數欄位".to_string());
                }
            }
            Value::String(s) => {
                let escaped = serde_json::to_string(s)
                    .map_err(|e| format!("JCS 字串序列化失敗: {}", e))?;
                out.push_str(&escaped);
            }
            Value::Array(arr) => {
                out.push('[');
                for (i, item) in arr.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    Self::write_jcs_value(item, false, out)?;
                }
                out.push(']');
            }
            Value::Object(map) => {
                let mut entries: Vec<(&String, &Value)> = map
                    .iter()
                    .filter(|(k, _)| !(is_root && (k.as_str() == "sig" || k.as_str() == "signature")))
                    .collect();
                entries.sort_by(|a, b| a.0.encode_utf16().cmp(b.0.encode_utf16()));

                out.push('{');
                for (i, (k, v)) in entries.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    let key_escaped = serde_json::to_string(*k)
                        .map_err(|e| format!("JCS 鍵名序列化失敗: {}", e))?;
                    out.push_str(&key_escaped);
                    out.push(':');
                    Self::write_jcs_value(v, false, out)?;
                }
                out.push('}');
            }
        }
        Ok(())
    }

    /// 使用 ring::signature (Ed25519) 驗證遠端配置簽章與單調遞增 config_rev 水位
    /// 簽驗原文固定為 b"tianhe-config-v1\n" || JCS(payload_without_sig)
    pub fn verify_config_signature_with_floor(
        json_str: &str,
        min_rev_floor: u64,
    ) -> Result<u64, String> {
        let root: Value = serde_json::from_str(json_str)
            .map_err(|e| format!("配置 JSON 解析失敗: {}", e))?;
        let obj = root
            .as_object()
            .ok_or_else(|| "配置根結構必須為 JSON Object".to_string())?;

        let effective_floor = min_rev_floor.max(Self::MIN_CONFIG_REV);
        let config_rev = obj
            .get("config_rev")
            .and_then(|v| v.as_u64())
            .ok_or_else(|| "缺少合法的整數 config_rev 欄位".to_string())?;

        if config_rev < effective_floor {
            return Err(format!(
                "偵測到配置版號回滾降級 (config_rev={} < floor={})",
                config_rev, effective_floor
            ));
        }

        let kid = obj
            .get("kid")
            .and_then(|v| v.as_str())
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "缺少合法 kid 金鑰識別碼".to_string())?;

        let pub_bytes = Self::get_ed25519_pubkey(kid)
            .ok_or_else(|| format!("未知或已撤銷之簽章金鑰 kid: {}", kid))?;

        let sig_b64 = obj
            .get("sig")
            .or_else(|| obj.get("signature"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "缺少 Ed25519 sig 簽章欄位".to_string())?;

        let sig_bytes = BASE64
            .decode(sig_b64)
            .map_err(|e| format!("簽章 Base64 解碼失敗: {}", e))?;
        if sig_bytes.len() != 64 {
            return Err(format!("Ed25519 簽章長度無效: {} bytes", sig_bytes.len()));
        }

        let canonical = Self::canonicalize_jcs_without_sig(&root)?;
        let domain_prefix = obfstr!("tianhe-config-v1\n").to_string();
        let mut msg = Vec::with_capacity(domain_prefix.len() + canonical.len());
        msg.extend_from_slice(domain_prefix.as_bytes());
        msg.extend_from_slice(canonical.as_bytes());

        let verifier = UnparsedPublicKey::new(&ED25519, &pub_bytes);
        verifier
            .verify(&msg, &sig_bytes)
            .map_err(|_| "Ed25519 配置簽章校驗失敗（疑似遭竄改或偽造）".to_string())?;

        Ok(config_rev)
    }

    /// 解密 Base64 編碼的 AES-256-CBC 密文
    /// 遵循 PKCS7 Padding，解密完成後立即將金鑰、IV 與工作緩衝區強制 zeroize 清零！
    pub fn decrypt_cbc(ciphertext_base64: &str) -> Result<String, String> {
        let mut key_bytes = obfstr!("5xfWh681lPHNamV89fKFuqZxQyAaBnjs").as_bytes().to_vec();
        let mut iv_bytes = obfstr!("s303Khc0kIFZtVeX").as_bytes().to_vec();

        let sanitized = ciphertext_base64
            .trim()
            .trim_matches('"')
            .trim_matches('\'')
            .replace(['"', '\'', ' ', '\n', '\r'], "");

        if sanitized.is_empty() {
            key_bytes.zeroize();
            iv_bytes.zeroize();
            return Err("密文字串為空".to_string());
        }

        let mut raw_data = match BASE64.decode(sanitized) {
            Ok(d) => d,
            Err(e) => {
                key_bytes.zeroize();
                iv_bytes.zeroize();
                return Err(format!("Base64 解碼失敗: {}", e));
            }
        };

        let cipher = match Aes256CbcDec::new_from_slices(&key_bytes, &iv_bytes) {
            Ok(c) => c,
            Err(e) => {
                key_bytes.zeroize();
                iv_bytes.zeroize();
                raw_data.zeroize();
                return Err(format!("AES 實例化失敗: {}", e));
            }
        };

        let result = match cipher.decrypt_padded_mut::<Pkcs7>(&mut raw_data) {
            Ok(decrypted_bytes) => String::from_utf8(decrypted_bytes.to_vec())
                .map_err(|e| format!("UTF-8 解析失敗: {}", e)),
            Err(e) => Err(format!("PKCS7 解密失敗: {}", e)),
        };

        key_bytes.zeroize();
        iv_bytes.zeroize();
        raw_data.zeroize();

        result
    }

    /// 加密明文字串為 Base64 (供單元測試與配置發布使用)
    pub fn encrypt_cbc(plaintext: &str) -> Result<String, String> {
        let mut key_bytes = obfstr!("5xfWh681lPHNamV89fKFuqZxQyAaBnjs").as_bytes().to_vec();
        let mut iv_bytes = obfstr!("s303Khc0kIFZtVeX").as_bytes().to_vec();

        let pt_bytes = plaintext.as_bytes();
        let buf_len = pt_bytes.len() + 16;
        let mut buf = vec![0u8; buf_len];
        buf[..pt_bytes.len()].copy_from_slice(pt_bytes);

        let cipher = Aes256CbcEnc::new_from_slices(&key_bytes, &iv_bytes)
            .map_err(|e| format!("AES Enc 實例化失敗: {}", e))?;

        let ct = cipher
            .encrypt_padded_mut::<Pkcs7>(&mut buf, pt_bytes.len())
            .map_err(|e| format!("PKCS7 加密失敗: {}", e))?;

        let encoded = BASE64.encode(ct);

        key_bytes.zeroize();
        iv_bytes.zeroize();
        buf.zeroize();

        Ok(encoded)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_vault_crypto_roundtrip() {
        let sample = r#"{"api_domain":"https://api.v2board.com","latest_version":"3.5.0","min_version":"3.3.1"}"#;
        let encrypted = VaultCrypto::encrypt_cbc(sample).expect("Encryption should succeed");
        assert!(!encrypted.is_empty());

        let decrypted = VaultCrypto::decrypt_cbc(&encrypted).expect("Decryption should succeed");
        assert_eq!(sample, decrypted);
    }

    #[test]
    fn test_vault_crypto_constants() {
        let doh = VaultCrypto::get_doh_endpoints();
        assert_eq!(doh.len(), 4);
        assert!(doh[0].contains("cloudflare-dns.com"));

        let ip_doh = VaultCrypto::get_ip_doh_endpoints();
        assert_eq!(ip_doh.len(), 6);
        assert!(ip_doh[0].contains("223.5.5.5"));

        let domains = VaultCrypto::get_config_domains();
        assert_eq!(domains.len(), 3);
        assert_eq!(domains[1], "cfg.0n21.com");

        let fallbacks = VaultCrypto::get_fallback_domains();
        assert_eq!(fallbacks.len(), 6);
        assert_eq!(fallbacks[0], "https://minnsoft.com");

        let secret = VaultCrypto::get_core_secret();
        assert_eq!(secret, "tianhe_sec_99a8b7c6d5e4");

        let oss = VaultCrypto::get_oss_url();
        assert!(oss.contains("thjsq999.oss-ap-southeast-1.aliyuncs.com"));
    }

    #[test]
    fn test_ed25519_jcs_golden_vectors_and_rollback_guard() {
        let gv1 = r#"{"Authentication":"天河网络","hosts":["https://minnsoft.com","https://my.acc1688.com","https://8.218.176.238:3389"],"host_source":"https://portal.thjs789.com/","latest_version":"3.5.0","min_version":"3.3.1","config_rev":150,"apk_url":"https://pkg.acc1688.com/android.apk","exe_url":"https://pkg.acc1688.com/setup.exe","dmg_url":"https://pkg.acc1688.com/mac.dmg","manifest_url":"https://pkg.acc1688.com/manifest.json","notice":1,"TrafficDetails":1,"OnlineTicket":1,"exchange":0,"kid":"k1","sig":"T1gpzU0ssrSxF5BbSn7bIOJ/tsL79xCE4aOPyt4snUmvrIHKeAKd9DGu5u6CZvS2jIDC4G0VGBr2XgpU0KwbBQ=="}"#;
        assert_eq!(VaultCrypto::verify_config_signature_with_floor(gv1, 0).unwrap(), 150);
        assert_eq!(VaultCrypto::verify_config_signature_with_floor(gv1, 150).unwrap(), 150);

        let gv2 = r#"{"Authentication":"天河网络","hosts":["https://minnsoft.com","https://8.218.176.238:8443"],"host_source":"https://portal.thjs789.com/","latest_version":"3.5.0","min_version":"3.3.1","config_rev":151,"kid":"k2","sig":"vVxuxcNTyFdmewbzTZkD6SKZgkJte4oDsKhPqFsx3Z4Ij5dCGAw1xE1yQmrXVnas0lujiUUi92Dd5HO8m18JDQ=="}"#;
        assert_eq!(VaultCrypto::verify_config_signature_with_floor(gv2, 150).unwrap(), 151);

        assert!(VaultCrypto::verify_config_signature_with_floor(gv1, 151).is_err());

        let tampered = gv1.replace("3.3.1", "3.3.0");
        assert!(VaultCrypto::verify_config_signature_with_floor(&tampered, 0).is_err());

        let bad_kid = gv1.replace(r#""kid":"k1""#, r#""kid":"k9""#);
        assert!(VaultCrypto::verify_config_signature_with_floor(&bad_kid, 0).is_err());

        let unsigned = r#"{"config_rev":999,"kid":"k1","hosts":["https://evil.example"]}"#;
        assert!(VaultCrypto::verify_config_signature_with_floor(unsigned, 0).is_err());

        let with_float = r#"{"config_rev":152,"kid":"k1","bad":1.5,"sig":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="}"#;
        assert!(VaultCrypto::verify_config_signature_with_floor(with_float, 0).is_err());
    }
}
