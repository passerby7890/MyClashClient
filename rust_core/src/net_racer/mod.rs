// rust_core/src/net_racer/mod.rs
pub mod doh_wire;

use crate::vault_crypto::VaultCrypto;
use futures::future::select_ok;
use std::net::IpAddr;
use std::pin::Pin;
use std::time::Duration;
use tokio::task::JoinSet;

pub struct NetRacer;

impl NetRacer {
    /// 獲取當前平台的純淨品牌 User-Agent (消除任何開源敏感字串)
    pub fn get_platform_ua() -> &'static str {
        #[cfg(target_os = "windows")]
        {
            "TianheNetwork/3.5.0 (Windows)"
        }
        #[cfg(target_os = "android")]
        {
            "TianheNetwork/3.5.0 (Android)"
        }
        #[cfg(target_os = "macos")]
        {
            "TianheNetwork/3.5.0 (macOS)"
        }
        #[cfg(not(any(target_os = "windows", target_os = "android", target_os = "macos")))]
        {
            "TianheNetwork/3.5.0 (Engine/Rust)"
        }
    }

    /// 判斷目標 URL 是否為純 IP 字面量（僅純 IP API 節點允許自簽憑證，域名強制系統 CA 校驗）
    pub fn is_ip_literal_url(url: &str) -> bool {
        let trimmed = url.trim();
        let after_scheme = match trimmed.split_once("://") {
            Some((_, rest)) => rest,
            None => trimmed,
        };
        let authority = after_scheme.split('/').next().unwrap_or("");
        let host_part = if authority.starts_with('[') {
            authority
                .strip_prefix('[')
                .and_then(|s| s.split(']').next())
                .unwrap_or("")
        } else {
            authority.split(':').next().unwrap_or("")
        };
        host_part.parse::<IpAddr>().is_ok()
    }

    /// 建立嚴格校驗 TLS 憑證的安全 HTTP Client (用於 DoH IP-SAN、OSS、R2 與正式網域)
    pub fn build_verified_client(timeout_ms: u64) -> Result<reqwest::Client, String> {
        reqwest::Client::builder()
            .no_proxy()
            .timeout(Duration::from_millis(timeout_ms))
            .connect_timeout(Duration::from_millis(timeout_ms.min(2500)))
            .pool_idle_timeout(Duration::from_secs(30))
            .build()
            .map_err(|e| format!("構建嚴格驗證 HTTP Client 失敗: {}", e))
    }

    /// 僅供純 IP 裸端點 (如 8.218.x.x / 8.219.x.x) 使用之直連 Client
    pub fn build_ip_direct_client(timeout_ms: u64) -> Result<reqwest::Client, String> {
        reqwest::Client::builder()
            .no_proxy()
            .danger_accept_invalid_certs(true)
            .timeout(Duration::from_millis(timeout_ms))
            .connect_timeout(Duration::from_millis(timeout_ms.min(2500)))
            .pool_idle_timeout(Duration::from_secs(30))
            .build()
            .map_err(|e| format!("構建 IP 直連 HTTP Client 失敗: {}", e))
    }

    /// Happy Eyeballs 2.5s 並發競速下載訂閱內容
    pub async fn race_download_subscription(
        candidate_hosts: Vec<String>,
        raw_relative_path: &str,
    ) -> Result<(String, String), String> {
        let mut hosts = candidate_hosts;
        if hosts.is_empty() {
            hosts = VaultCrypto::get_fallback_domains();
        }

        let mut path_meta = raw_relative_path.to_string();
        if path_meta.contains("flag=clash") {
            path_meta = path_meta.replace("flag=clash", "flag=meta");
        } else if !path_meta.contains("flag=") {
            let sep = if path_meta.contains('?') { "&" } else { "?" };
            path_meta = format!("{}{}flag=meta", path_meta, sep);
        }

        let ua = Self::get_platform_ua();

        match Self::execute_race(&hosts, &path_meta, ua, 2500).await {
            Ok((winner, body)) => {
                if body.contains("proxies:") || body.contains("proxy-groups:") {
                    return Ok((winner, body));
                }
                let path_fallback = path_meta.replace("flag=meta", "flag=clashmeta");
                if let Ok((w, b)) = Self::execute_race(&hosts, &path_fallback, ua, 2500).await {
                    return Ok((w, b));
                }
                Ok((winner, body))
            }
            Err(_) => {
                let path_fallback = path_meta.replace("flag=meta", "flag=clashmeta");
                Self::execute_race(&hosts, &path_fallback, ua, 3500).await
            }
        }
    }

    async fn execute_race(
        hosts: &[String],
        relative_path: &str,
        user_agent: &str,
        timeout_ms: u64,
    ) -> Result<(String, String), String> {
        let verified_client = Self::build_verified_client(timeout_ms)?;
        let ip_client = Self::build_ip_direct_client(timeout_ms)?;
        let mut tasks = Vec::new();

        for host in hosts {
            let clean_host = host.trim().trim_end_matches('/').to_string();
            let mut final_host = clean_host.clone();
            if final_host.ends_with("/api/v1") {
                final_host = final_host[..final_host.len() - 7].to_string();
            }
            let target_url = format!("{}{}", final_host, relative_path);
            let c = if Self::is_ip_literal_url(&final_host) {
                ip_client.clone()
            } else {
                verified_client.clone()
            };
            let ua = user_agent.to_string();

            tasks.push(Box::pin(async move {
                let resp = c
                    .get(&target_url)
                    .header("User-Agent", ua)
                    .send()
                    .await
                    .map_err(|e| e.to_string())?;

                let status = resp.status();
                if status.is_success() {
                    let text = resp.text().await.map_err(|e| e.to_string())?;
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        return Ok((clean_host, text));
                    }
                }
                Err(format!("端點 {} 響應無效: {}", clean_host, status))
            }));
        }

        if tasks.is_empty() {
            return Err("候選競速端點清單為空".to_string());
        }

        let (winner, _) = select_ok(tasks)
            .await
            .map_err(|_| "全量候選主機並發競速下載皆失敗".to_string())?;

        Ok(winner)
    }

    /// 嚴格解密並驗簽遠端配置文字（無明文 { 回退漏洞、強制 Ed25519 + config_rev >= floor）
    pub fn decrypt_and_verify_remote_payload(
        raw_ciphertext: &str,
        min_rev_floor: u64,
    ) -> Result<(u64, String), String> {
        let decrypted = VaultCrypto::decrypt_cbc(raw_ciphertext)?;
        let rev = VaultCrypto::verify_config_signature_with_floor(&decrypted, min_rev_floor)?;
        Ok((rev, decrypted))
    }

    /// 透過阿里雲 OSS 端點獲取並嚴格 AES 解密 + Ed25519 驗簽動態線路設定
    pub async fn fetch_oss_dynamic_config_with_floor(
        min_rev_floor: u64,
    ) -> Result<(u64, String), String> {
        let oss_url = VaultCrypto::get_oss_url();
        let client = Self::build_verified_client(3000)?;

        let resp = client
            .get(&oss_url)
            .header("User-Agent", Self::get_platform_ua())
            .send()
            .await
            .map_err(|e| format!("請求 OSS 設定失敗: {}", e))?;

        if !resp.status().is_success() {
            return Err(format!("OSS 響應 HTTP 狀態碼非 200: {}", resp.status()));
        }

        let raw_body = resp
            .text()
            .await
            .map_err(|e| format!("讀取 OSS 內容失敗: {}", e))?;

        Self::decrypt_and_verify_remote_payload(&raw_body, min_rev_floor)
    }

    pub async fn fetch_oss_dynamic_config() -> Result<String, String> {
        Self::fetch_oss_dynamic_config_with_floor(0)
            .await
            .map(|(_, json_str)| json_str)
    }

    async fn query_single_doh_verified(
        endpoint: &str,
        domain: &str,
        use_wire: bool,
        min_rev_floor: u64,
    ) -> Result<(u64, String), String> {
        let client = Self::build_verified_client(3000)?;
        let txt_candidates: Vec<String> = if use_wire {
            doh_wire::query_wire_doh(&client, endpoint, domain, Self::get_platform_ua()).await?
        } else {
            let url = format!("{}?name={}&type=TXT", endpoint, domain);
            let resp = client
                .get(&url)
                .header("Accept", "application/dns-json")
                .header("User-Agent", Self::get_platform_ua())
                .send()
                .await
                .map_err(|e| e.to_string())?;

            if !resp.status().is_success() {
                return Err(format!("DoH status: {}", resp.status()));
            }

            let json_val: serde_json::Value = resp.json().await.map_err(|e| e.to_string())?;
            let answers = json_val
                .get("Answer")
                .and_then(|a| a.as_array())
                .ok_or_else(|| "DoH 無 TXT Answer".to_string())?;

            let mut items = Vec::new();
            for ans in answers {
                let rtype = ans.get("type").and_then(|t| t.as_u64()).unwrap_or(16);
                if rtype == 16 {
                    if let Some(d) = ans.get("data").and_then(|v| v.as_str()) {
                        let trimmed = d.trim();
                        if !trimmed.is_empty() {
                            items.push(trimmed.to_string());
                        }
                    }
                }
            }
            if items.is_empty() {
                return Err("DoH Answer 中無 TXT 紀錄".to_string());
            }
            items
        };

        let mut last_err = "DoH TXT 未通過解密與簽章驗證".to_string();
        for txt in txt_candidates {
            match Self::decrypt_and_verify_remote_payload(&txt, min_rev_floor) {
                Ok(verified) => return Ok(verified),
                Err(e) => last_err = e,
            }
        }
        Err(last_err)
    }

    pub async fn collect_highest_rev_from_join_set(
        mut set: JoinSet<Result<(u64, String), String>>,
        collect_window_ms: u64,
        total_timeout_ms: u64,
    ) -> Result<(u64, String), String> {
        let overall_sleep = tokio::time::sleep(Duration::from_millis(total_timeout_ms));
        tokio::pin!(overall_sleep);

        let mut window_sleep: Option<Pin<Box<tokio::time::Sleep>>> = None;
        let mut best: Option<(u64, String)> = None;

        loop {
            tokio::select! {
                _ = &mut overall_sleep => {
                    break;
                }
                _ = async {
                    if let Some(ref mut ws) = window_sleep {
                        ws.as_mut().await;
                    } else {
                        std::future::pending::<()>().await;
                    }
                } => {
                    break;
                }
                res = set.join_next() => {
                    match res {
                        None => break,
                        Some(Ok(Ok((rev, json_str)))) => {
                            if best.as_ref().map(|b| rev > b.0).unwrap_or(true) {
                                best = Some((rev, json_str));
                            }
                            if window_sleep.is_none() {
                                window_sleep = Some(Box::pin(tokio::time::sleep(Duration::from_millis(collect_window_ms))));
                            }
                        }
                        Some(_) => {}
                    }
                }
            }
        }

        set.abort_all();
        best.ok_or_else(|| "全量線上配置查詢皆失敗或未通過 Ed25519 驗簽與防回滾檢查".to_string())
    }

    pub async fn resolve_remote_config_parallel_with_floor(
        min_rev_floor: u64,
    ) -> Result<String, String> {
        let ip_doh_endpoints = VaultCrypto::get_ip_doh_endpoints();
        let domain_doh_endpoints = VaultCrypto::get_doh_endpoints();
        let config_domains = VaultCrypto::get_config_domains();

        let mut set: JoinSet<Result<(u64, String), String>> = JoinSet::new();

        set.spawn(async move { Self::fetch_oss_dynamic_config_with_floor(min_rev_floor).await });

        for ep in ip_doh_endpoints {
            for dom in &config_domains {
                let e = ep.clone();
                let d = dom.clone();
                set.spawn(async move {
                    Self::query_single_doh_verified(&e, &d, true, min_rev_floor).await
                });
            }
        }

        for ep in domain_doh_endpoints {
            let use_wire = ep.ends_with("/dns-query");
            for dom in &config_domains {
                let e = ep.clone();
                let d = dom.clone();
                set.spawn(async move {
                    Self::query_single_doh_verified(&e, &d, use_wire, min_rev_floor).await
                });
            }
        }

        let (_rev, json_str) = Self::collect_highest_rev_from_join_set(set, 400, 6500).await?;
        Ok(json_str)
    }

    pub async fn resolve_remote_config_parallel() -> Result<String, String> {
        Self::resolve_remote_config_parallel_with_floor(0).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_platform_ua() {
        let ua = NetRacer::get_platform_ua();
        assert!(ua.starts_with("TianheNetwork/3.5.0"));
        assert!(!ua.contains("Clash"));
        assert!(!ua.contains("Meta"));
    }

    #[test]
    fn test_is_ip_literal_url_policy() {
        assert!(NetRacer::is_ip_literal_url("https://8.219.196.216:3389"));
        assert!(NetRacer::is_ip_literal_url("https://[::1]:8443/api"));
        assert!(!NetRacer::is_ip_literal_url("https://minnsoft.com"));
        assert!(!NetRacer::is_ip_literal_url("https://pkg.acc1688.com/manifest.json"));
    }

    #[test]
    fn test_reject_plaintext_json_backdoor() {
        let plaintext = r#"{"api_domain":"https://evil.example","config_rev":999}"#;
        assert!(NetRacer::decrypt_and_verify_remote_payload(plaintext, 0).is_err());

        let unsigned_cipher = VaultCrypto::encrypt_cbc(plaintext).unwrap();
        assert!(NetRacer::decrypt_and_verify_remote_payload(&unsigned_cipher, 0).is_err());
    }

    #[tokio::test]
    async fn test_400ms_collection_window_picks_highest_rev() {
        let mut set: JoinSet<Result<(u64, String), String>> = JoinSet::new();
        set.spawn(async {
            tokio::time::sleep(Duration::from_millis(10)).await;
            Ok((150u64, r#"{"config_rev":150}"#.to_string()))
        });
        set.spawn(async {
            tokio::time::sleep(Duration::from_millis(80)).await;
            Ok((151u64, r#"{"config_rev":151}"#.to_string()))
        });
        set.spawn(async {
            tokio::time::sleep(Duration::from_millis(700)).await;
            Ok((152u64, r#"{"config_rev":152}"#.to_string()))
        });
        set.spawn(async { Err::<(u64, String), String>("TLS IP SAN mismatch".to_string()) });

        let (rev, json) = NetRacer::collect_highest_rev_from_join_set(set, 400, 3000)
            .await
            .expect("should resolve highest rev inside 400ms window");
        assert_eq!(rev, 151);
        assert!(json.contains("151"));
    }
}
