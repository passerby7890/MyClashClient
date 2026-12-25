// rust_core/src/yaml_engine/mod.rs
use crate::vault_crypto::VaultCrypto;
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use lazy_static::lazy_static;
use obfstr::obfstr;
use serde::{Deserialize, Serialize};
use serde_yaml::{Mapping, Value};
use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::sync::RwLock;

lazy_static! {
    /// 🔒 節點機密金庫：36+ 顆真實節點資料（含原生 IP、Port、UUID、Password）
    /// 100% 封鎖在 Rust 靜態記憶體中，絕不向 Dart/UI 層暴露！
    pub static ref VAULT_PROXIES: RwLock<Vec<Value>> = RwLock::new(Vec::new());

    /// 🔒 V2Board 原始分流範本母體（包含 dns, rules, rule-providers, proxy-groups, sniffer 等）
    pub static ref VAULT_BASE_TEMPLATE: RwLock<Option<Value>> = RwLock::new(None);
}

/// UI 專用安全節點描述符 (100% 零機密)
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct SafeNodeDescriptor {
    pub id: usize,
    pub name: String,
    pub protocol: String,
    pub country_code: String,
}

pub struct YamlEngine;

impl YamlEngine {
    /// 解析 V2Board 下發之訂閱字串 (支援 Base64、RUST_ENC AES密文自動解碼或原始 YAML)
    /// 將真實節點與規則母體鎖入 Rust 靜態金庫，僅回傳安全描述符清單給 Dart
    pub fn parse_and_vault(raw_content: &str) -> Result<Vec<SafeNodeDescriptor>, String> {
        let trimmed_initial = raw_content.trim();
        let decrypted_owned;
        let content_trimmed = if let Some(cipher) = trimmed_initial.strip_prefix("RUST_ENC:") {
            decrypted_owned = VaultCrypto::decrypt_cbc(cipher)?;
            decrypted_owned.trim()
        } else {
            trimmed_initial
        };

        let yaml_str = if !content_trimmed.contains("proxies:") && !content_trimmed.contains("proxy-groups:") {
            match BASE64.decode(content_trimmed.replace(['\n', '\r', ' '], "")) {
                Ok(bytes) => String::from_utf8(bytes).unwrap_or_else(|_| content_trimmed.to_string()),
                Err(_) => content_trimmed.to_string(),
            }
        } else {
            content_trimmed.to_string()
        };

        let sanitized_yaml: String = yaml_str
            .chars()
            .filter(|c| !c.is_control() || matches!(c, '\n' | '\r' | '\t'))
            .collect();

        let root: Value = serde_yaml::from_str(&sanitized_yaml)
            .map_err(|e| format!("YAML 解析失敗: {}", e))?;

        let proxies_seq = root.get("proxies")
            .and_then(|p| p.as_sequence())
            .ok_or_else(|| "YAML 未包含有效的 'proxies' 節點陣列".to_string())?;

        let mut sanitized_proxies = Vec::new();
        let mut descriptors = Vec::new();
        let mut seen_names: HashMap<String, usize> = HashMap::new();

        for proxy in proxies_seq {
            let mut proxy_map = match proxy.as_mapping() {
                Some(m) => m.clone(),
                None => continue,
            };

            let raw_name = proxy_map.get(&Value::String("name".to_string()))
                .and_then(|v| v.as_str())
                .unwrap_or("Node")
                .chars()
                .map(|c| if c.is_control() { ' ' } else { c })
                .collect::<String>()
                .trim()
                .to_string();
            let clean_name = if raw_name.is_empty() { "Node".to_string() } else { raw_name };

            // 過濾髒訂閱提示資訊節點
            let lower_name = clean_name.to_lowercase();
            if lower_name.contains("剩餘流量") || lower_name.contains("剩余流量") || lower_name.contains("過期時間") || lower_name.contains("过期时间") || lower_name.contains("官網") || lower_name.contains("官网") {
                continue;
            }

            // 重名防護與消毒 (例如 "香港 01" -> "香港 01 #2")
            let count = seen_names.entry(clean_name.clone()).or_insert(0);
            *count += 1;
            let unique_name = if *count > 1 {
                format!("{} #{}", clean_name, *count)
            } else {
                clean_name
            };

            // 更新節點名稱
            proxy_map.insert(
                Value::String("name".to_string()),
                Value::String(unique_name.clone()),
            );

            // 協議相容性消毒 (ANYTLS / VLESS 強型別防呆)
            let proto_raw = proxy_map.get(&Value::String("type".to_string()))
                .and_then(|v| v.as_str())
                .unwrap_or("UNKNOWN")
                .trim()
                .to_lowercase();
            proxy_map.insert(Value::String("type".to_string()), Value::String(proto_raw.clone()));

            if proto_raw == "anytls" {
                let uuid_val = proxy_map.get(&Value::String("uuid".to_string())).cloned();
                let pass_val = proxy_map.get(&Value::String("password".to_string())).cloned();
                if pass_val.is_none() {
                    if let Some(u) = uuid_val {
                        proxy_map.insert(Value::String("password".to_string()), u);
                    }
                } else if uuid_val.is_none() {
                    if let Some(p) = pass_val {
                        proxy_map.insert(Value::String("uuid".to_string()), p);
                    }
                }
            } else if proto_raw == "vless" {
                if !proxy_map.contains_key(&Value::String("uuid".to_string())) {
                    if let Some(p) = proxy_map.get(&Value::String("password".to_string())).cloned() {
                        proxy_map.insert(Value::String("uuid".to_string()), p);
                    }
                }
                if !proxy_map.contains_key(&Value::String("network".to_string())) {
                    proxy_map.insert(Value::String("network".to_string()), Value::String("tcp".to_string()));
                }
            }

            let country = Self::extract_country_code(&unique_name);
            let id = descriptors.len();

            descriptors.push(SafeNodeDescriptor {
                id,
                name: unique_name,
                protocol: proto_raw.to_uppercase(),
                country_code: country,
            });

            sanitized_proxies.push(Value::Mapping(proxy_map));
        }

        if sanitized_proxies.is_empty() {
            return Err("未解析出任何有效代理節點".to_string());
        }

        // 鎖入 Rust 私有金庫
        {
            let mut vault_p = VAULT_PROXIES.write().unwrap();
            *vault_p = sanitized_proxies;
        }
        {
            let mut vault_t = VAULT_BASE_TEMPLATE.write().unwrap();
            *vault_t = Some(root);
        }

        Ok(descriptors)
    }

    /// 根據節點名稱智慧提取國家/地區 ISO 代碼
    pub fn extract_country_code(name: &str) -> String {
        let upper = name.to_uppercase();
        if upper.contains("香港") || upper.contains("HK") || upper.contains("HONG KONG") {
            "HK".to_string()
        } else if upper.contains("日本") || upper.contains("JP") || upper.contains("JAPAN") || upper.contains("东京") || upper.contains("大阪") {
            "JP".to_string()
        } else if upper.contains("美國") || upper.contains("美国") || upper.contains("US") || upper.contains("USA") || upper.contains("洛杉矶") || upper.contains("硅谷") {
            "US".to_string()
        } else if upper.contains("新加坡") || upper.contains("SG") || upper.contains("SINGAPORE") || upper.contains("狮城") {
            "SG".to_string()
        } else if upper.contains("台灣") || upper.contains("台湾") || upper.contains("TW") || upper.contains("TAIWAN") || upper.contains("台北") {
            "TW".to_string()
        } else if upper.contains("韓國") || upper.contains("韩国") || upper.contains("KR") || upper.contains("KOREA") || upper.contains("首尔") {
            "KR".to_string()
        } else if upper.contains("英國") || upper.contains("英国") || upper.contains("UK") || upper.contains("GB") || upper.contains("伦敦") {
            "GB".to_string()
        } else if upper.contains("德國") || upper.contains("德国") || upper.contains("DE") || upper.contains("GERMANY") || upper.contains("法兰克福") {
            "DE".to_string()
        } else {
            "UN".to_string()
        }
    }

    /// 冷啟動時生成 L0 單節點切片配置並安全寫入指定路徑 (供桌面/單元測試單節點驗證)
    pub fn prepare_l0_config(
        node_id: usize,
        routing_mode: &str,
        output_path: &str,
        secret: &str,
    ) -> Result<(), String> {
        let yaml_str = Self::generate_slice_yaml(node_id, routing_mode, secret)?;
        Self::write_config_file(output_path, &yaml_str)
    }

    /// 冷啟動時生成全節點池 L0 配置並安全寫入指定路徑 (供桌面端指標熱切換引擎一次載入，載入後立即閱後即焚)
    pub fn prepare_l0_pool_config(
        node_id: usize,
        routing_mode: &str,
        output_path: &str,
        secret: &str,
    ) -> Result<(), String> {
        let yaml_str = Self::generate_pool_yaml(node_id, routing_mode, secret)?;
        Self::write_config_file(output_path, &yaml_str)
    }

    fn write_config_file(output_path: &str, yaml_str: &str) -> Result<(), String> {
        if let Some(parent) = Path::new(output_path).parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(output_path, yaml_str)
            .map_err(|e| format!("寫入 L0 設定檔失敗: {}", e))?;
        Ok(())
    }

    /// 取得母體範本中所有可供指標熱切換的策略組名稱 (含 PROXY / GLOBAL)
    pub fn get_select_group_names() -> Vec<String> {
        let vault_t = VAULT_BASE_TEMPLATE.read().unwrap();
        let mut names: Vec<String> = Vec::new();
        let mut seen: HashSet<String> = HashSet::new();

        if let Some(raw_groups) = vault_t.as_ref().and_then(|d| d.get("proxy-groups")).and_then(|g| g.as_sequence()) {
            for rg in raw_groups {
                if let Some(gmap) = rg.as_mapping() {
                    let gname = gmap
                        .get(&Value::String("name".to_string()))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim();
                    let gtype = gmap
                        .get(&Value::String("type".to_string()))
                        .and_then(|v| v.as_str())
                        .unwrap_or("select")
                        .trim()
                        .to_lowercase();
                    if !gname.is_empty() && (gtype == "select" || gtype.is_empty()) {
                        if seen.insert(gname.to_string()) {
                            names.push(gname.to_string());
                        }
                    }
                }
            }
        }

        for fallback in ["PROXY", "GLOBAL"] {
            if seen.insert(fallback.to_string()) {
                names.push(fallback.to_string());
            }
        }
        names
    }

    /// 閱後即焚：以零字節覆寫並刪除敏感設定檔
    pub fn shred_file(file_path: &str) -> Result<(), String> {
        let path = Path::new(file_path);
        if !path.exists() {
            return Ok(());
        }
        if let Ok(meta) = fs::metadata(path) {
            let len = meta.len() as usize;
            if len > 0 {
                if let Ok(mut f) = OpenOptions::new().write(true).open(path) {
                    let zeros = vec![0u8; len];
                    let _ = f.write_all(&zeros);
                    let _ = f.flush();
                }
            }
        }
        fs::remove_file(path).map_err(|e| format!("刪除檔案失敗: {}", e))?;
        Ok(())
    }

    /// 生成單節點切片 YAML (僅包含當前選中之 1 顆節點，並完整繼承與重映射母體 proxy-groups/dns/rules)
    pub fn generate_slice_yaml(
        node_id: usize,
        routing_mode: &str,
        secret: &str,
    ) -> Result<String, String> {
        Self::generate_yaml_internal(node_id, routing_mode, secret, false)
    }

    /// 生成全節點池啟動 YAML (包含金庫全部節點，將選中節點置頂，專供單次啟動 + 後續 PUT /proxies 指標熱切換)
    pub fn generate_pool_yaml(
        node_id: usize,
        routing_mode: &str,
        secret: &str,
    ) -> Result<String, String> {
        Self::generate_yaml_internal(node_id, routing_mode, secret, true)
    }

    fn generate_yaml_internal(
        node_id: usize,
        routing_mode: &str,
        secret: &str,
        include_all_nodes: bool,
    ) -> Result<String, String> {
        let vault_p = VAULT_PROXIES.read().unwrap();
        let target_node = vault_p.get(node_id)
            .or_else(|| vault_p.first())
            .ok_or_else(|| "金庫中無可用節點".to_string())?;

        let node_name = target_node.get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("Node")
            .to_string();

        let vault_t = VAULT_BASE_TEMPLATE.read().unwrap();
        let base_doc = vault_t.as_ref();

        let lower_mode = routing_mode.to_lowercase();
        let valid_mode = if lower_mode.starts_with("global") {
            "global"
        } else if lower_mode.starts_with("direct") {
            "direct"
        } else {
            "rule"
        };

        let mut buffer = String::new();
        buffer.push_str("# Tianhe Network Rust Core Configuration\n");
        buffer.push_str("mixed-port: 7890\n");
        buffer.push_str("allow-lan: false\n");
        buffer.push_str("bind-address: \"127.0.0.1\"\n");
        buffer.push_str(&format!("mode: {}\n", valid_mode));
        buffer.push_str("log-level: silent\n");
        buffer.push_str("ipv6: false\n");
        buffer.push_str("tcp-concurrent: true\n");
        buffer.push_str("unified-delay: true\n");
        buffer.push_str("external-controller: 127.0.0.1:9090\n");
        let safe_secret: String = secret
            .chars()
            .filter(|c| !c.is_control())
            .collect::<String>()
            .replace('\\', "\\\\")
            .replace('"', "\\\"");
        buffer.push_str(&format!("secret: \"{}\"\n", safe_secret));
        buffer.push_str("geo-auto-update: false\n");
        buffer.push_str("geodata-mode: false\n");
        buffer.push_str("geodata-loader: memconservative\n\n");

        // TUN 區塊 (規則/全局模式為 false；TUN 模式下鎖定 1400 黃金 MTU，支援 mixed / gvisor 協議棧)
        let is_tun = lower_mode == "tun" || lower_mode.starts_with("tun:");
        let tun_stack = if lower_mode.ends_with(":gvisor") { "gvisor" } else { "mixed" };
        buffer.push_str(&format!("tun:\n  enable: {}\n  stack: {}\n  mtu: 1400\n  dns-hijack:\n    - \"any:53\"\n    - \"tcp://any:53\"\n  auto-route: true\n  auto-detect-interface: true\n\n", is_tun, tun_stack));

        // Sniffer 區塊
        buffer.push_str("sniffer:\n  enable: true\n  sniff:\n    TLS:\n      ports: [443, 8443]\n    HTTP:\n      ports: [80, 8080-8880]\n  force-domain:\n    - \"+.netflix.com\"\n    - \"+.spotify.com\"\n  skip-domain:\n    - \"Mijia Cloud\"\n\n");

        // DNS 區塊 (繼承並清洗 "*"，注入 22 組全平台避讓白名單，並自動將誤置頂格的 fallback-filter 歸入 dns:)
        let vendor_filters: [&str; 22] = [
            "+.market.xiaomi.com",
            "weatherapi.market.xiaomi.com",
            "+.hicloud.com",
            "+.vmall.com",
            "connectivitycheck.platform.hicloud.com",
            "+.heytapmobile.com",
            "+.oppo.com",
            "+.coloros.com",
            "+.vivoglobal.com",
            "+.vivo.com",
            "+.meizu.com",
            "*.lan",
            "+.local",
            "+.msftconnecttest.com",
            "+.msftncsi.com",
            "connectivitycheck.gstatic.com",
            "time.*.com",
            "ntp.*.com",
            "+.stun.*",
            "localhost.ptlogin2.qq.com",
            "+.srv.nintendo.net",
            "swscan.apple.com",
        ];

        if let Some(dns_val) = base_doc.and_then(|d| d.get("dns")) {
            let mut dns_map = dns_val.as_mapping().cloned().unwrap_or_default();
            dns_map.insert(Value::String("enable".to_string()), Value::Bool(true));
            dns_map.insert(Value::String("listen".to_string()), Value::String("127.0.0.1:1053".to_string()));
            dns_map.insert(Value::String("ipv6".to_string()), Value::Bool(false));
            dns_map.insert(Value::String("enhanced-mode".to_string()), Value::String("fake-ip".to_string()));
            dns_map.insert(Value::String("fake-ip-range".to_string()), Value::String("198.18.0.1/16".to_string()));
            dns_map.insert(Value::String("cache-algorithm".to_string()), Value::String("arc".to_string()));

            let ff_key = Value::String("fallback-filter".to_string());
            if !dns_map.contains_key(&ff_key) {
                if let Some(top_ff) = base_doc.and_then(|d| d.get("fallback-filter")) {
                    dns_map.insert(ff_key, top_ff.clone());
                }
            }

            let mut merged_filters: Vec<Value> = Vec::new();
            let mut seen_filters: HashSet<String> = HashSet::new();
            if let Some(existing) = dns_map.get(&Value::String("fake-ip-filter".to_string())).and_then(|v| v.as_sequence()) {
                for item in existing {
                    if let Some(s) = item.as_str() {
                        let t = s.trim();
                        if !t.is_empty() && t != "*" && seen_filters.insert(t.to_string()) {
                            merged_filters.push(Value::String(t.to_string()));
                        }
                    }
                }
            }
            for vf in vendor_filters {
                if seen_filters.insert(vf.to_string()) {
                    merged_filters.push(Value::String(vf.to_string()));
                }
            }
            dns_map.insert(Value::String("fake-ip-filter".to_string()), Value::Sequence(merged_filters));

            buffer.push_str(&format!("dns:\n{}\n", Self::indent_yaml(&Value::Mapping(dns_map), 2)));
        } else {
            let cf_doh = obfstr!("https://cloudflare-dns.com/dns-query").to_string();
            let ali_doh = obfstr!("https://dns.alidns.com/dns-query").to_string();
            let filter_lines: String = vendor_filters
                .iter()
                .map(|vf| format!("    - \"{}\"", vf))
                .collect::<Vec<_>>()
                .join("\n");
            buffer.push_str(&format!(
                "dns:\n  enable: true\n  listen: 127.0.0.1:1053\n  ipv6: false\n  enhanced-mode: fake-ip\n  fake-ip-range: 198.18.0.1/16\n  cache-algorithm: arc\n  fake-ip-filter:\n{}\n  default-nameserver:\n    - 223.5.5.5\n    - 119.29.29.29\n  nameserver:\n    - {}\n    - {}\n\n",
                filter_lines, ali_doh, cf_doh
            ));
        }

        // 蒐集全量節點名稱清單（選定節點排第 1 位，確保初次啟動預設選中）
        let mut ordered_node_names: Vec<String> = vec![node_name.clone()];
        let mut seen_node_names: HashSet<String> = HashSet::from([node_name.clone()]);
        if include_all_nodes {
            for p in vault_p.iter() {
                if let Some(pname) = p.get("name").and_then(|v| v.as_str()) {
                    if seen_node_names.insert(pname.to_string()) {
                        ordered_node_names.push(pname.to_string());
                    }
                }
            }
        }

        // proxies 陣列：全節點池模式寫入全部節點；單節點切片僅寫入 1 顆選中節點
        buffer.push_str("proxies:\n");
        if include_all_nodes {
            for p in vault_p.iter() {
                buffer.push_str(&format!("  - {}\n", Self::indent_yaml(p, 4).trim_start()));
            }
            buffer.push('\n');
        } else {
            buffer.push_str(&format!("  - {}\n\n", Self::indent_yaml(target_node, 4).trim_start()));
        }

        // 策略組 proxy-groups (繼承與重映射母體)
        let mut final_groups: Vec<Mapping> = Vec::new();
        let special_keywords: HashSet<&str> = ["DIRECT", "REJECT", "PASS", "COMPATIBLE", "GLOBAL"].into_iter().collect();

        if let Some(raw_groups) = base_doc.and_then(|d| d.get("proxy-groups")).and_then(|g| g.as_sequence()) {
            let valid_group_names: HashSet<String> = raw_groups
                .iter()
                .filter_map(|g| g.get("name").and_then(|n| n.as_str()).map(|s| s.to_string()))
                .collect();

            for rg in raw_groups {
                if let Some(mut gmap) = rg.as_mapping().cloned() {
                    let gname = gmap.get(&Value::String("name".to_string())).and_then(|v| v.as_str()).unwrap_or("").to_string();
                    if gname.is_empty() { continue; }

                    let mut new_proxies: Vec<String> = Vec::new();
                    let mut seen: HashSet<String> = HashSet::new();
                    let mut had_concrete_proxy = false;

                    if let Some(orig) = gmap.get(&Value::String("proxies".to_string())).and_then(|p| p.as_sequence()) {
                        for entry in orig {
                            if let Some(s) = entry.as_str() {
                                let trimmed = s.trim();
                                if trimmed.is_empty() { continue; }
                                if valid_group_names.contains(trimmed) || special_keywords.contains(trimmed.to_uppercase().as_str()) {
                                    if seen.insert(trimmed.to_string()) {
                                        new_proxies.push(trimmed.to_string());
                                    }
                                } else {
                                    had_concrete_proxy = true;
                                    if !include_all_nodes && seen.insert(node_name.clone()) {
                                        new_proxies.push(node_name.clone());
                                    }
                                }
                            }
                        }
                    }

                    if include_all_nodes {
                        if had_concrete_proxy || new_proxies.is_empty() || gname == "PROXY" || gname == "GLOBAL" {
                            let preserved_refs = new_proxies;
                            new_proxies = Vec::new();
                            seen.clear();
                            for pname in &ordered_node_names {
                                if seen.insert(pname.clone()) {
                                    new_proxies.push(pname.clone());
                                }
                            }
                            for r in preserved_refs {
                                if r != gname && seen.insert(r.clone()) {
                                    new_proxies.push(r);
                                }
                            }
                        }
                    } else {
                        if !seen.contains(&node_name) {
                            new_proxies.insert(0, node_name.clone());
                        } else {
                            new_proxies.retain(|x| x != &node_name);
                            new_proxies.insert(0, node_name.clone());
                        }
                    }

                    let val_list: Vec<Value> = new_proxies.into_iter().map(Value::String).collect();
                    gmap.insert(Value::String("proxies".to_string()), Value::Sequence(val_list));
                    final_groups.push(gmap);
                }
            }
        }

        // 保底注入 PROXY 與 GLOBAL 策略組
        let has_proxy = final_groups.iter().any(|g| g.get(&Value::String("name".to_string())).and_then(|n| n.as_str()) == Some("PROXY"));
        if !has_proxy {
            let mut m = Mapping::new();
            m.insert(Value::String("name".to_string()), Value::String("PROXY".to_string()));
            m.insert(Value::String("type".to_string()), Value::String("select".to_string()));
            let mut list: Vec<Value> = if include_all_nodes {
                ordered_node_names.iter().cloned().map(Value::String).collect()
            } else {
                vec![Value::String(node_name.clone())]
            };
            list.push(Value::String("DIRECT".to_string()));
            m.insert(Value::String("proxies".to_string()), Value::Sequence(list));
            final_groups.insert(0, m);
        }

        let has_global = final_groups.iter().any(|g| g.get(&Value::String("name".to_string())).and_then(|n| n.as_str()) == Some("GLOBAL"));
        if !has_global {
            let mut m = Mapping::new();
            m.insert(Value::String("name".to_string()), Value::String("GLOBAL".to_string()));
            m.insert(Value::String("type".to_string()), Value::String("select".to_string()));
            let mut list: Vec<Value> = if include_all_nodes {
                ordered_node_names.iter().cloned().map(Value::String).collect()
            } else {
                vec![Value::String(node_name.clone())]
            };
            list.push(Value::String("PROXY".to_string()));
            list.push(Value::String("DIRECT".to_string()));
            m.insert(Value::String("proxies".to_string()), Value::Sequence(list));
            final_groups.push(m);
        }

        buffer.push_str("proxy-groups:\n");
        for grp in final_groups {
            buffer.push_str(&format!("  - {}\n", Self::indent_yaml(&Value::Mapping(grp), 4).trim_start()));
        }
        buffer.push('\n');

        // 繼承母體的 rule-providers
        if let Some(rp_val) = base_doc.and_then(|d| d.get("rule-providers")) {
            buffer.push_str(&format!("rule-providers:\n{}\n\n", Self::indent_yaml(rp_val, 2)));
        }

        // 繼承母體的 rules
        if let Some(rules_val) = base_doc.and_then(|d| d.get("rules")) {
            buffer.push_str(&format!("rules:\n{}\n", Self::indent_yaml(rules_val, 2)));
        } else {
            buffer.push_str("rules:\n  - DOMAIN-SUFFIX,local,DIRECT\n  - IP-CIDR,127.0.0.0/8,DIRECT\n  - GEOSITE,gfw,PROXY\n  - GEOSITE,geolocation-!cn,PROXY\n  - GEOIP,CN,DIRECT\n  - MATCH,PROXY\n");
        }

        Ok(buffer)
    }

    /// 在連線狀態下，並發直推 9090 端口執行純指標熱切換並切斷舊長連線 (零 Geo 庫重載，< 15ms)
    pub async fn select_node_and_apply(
        node_id: usize,
        routing_mode: &str,
        secret: &str,
    ) -> Result<(), String> {
        let node_name = {
            let vault_p = VAULT_PROXIES.read().unwrap();
            let target_node = vault_p
                .get(node_id)
                .or_else(|| vault_p.first())
                .ok_or_else(|| "金庫中無可用節點".to_string())?;
            target_node
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("Node")
                .to_string()
        };

        let lower_mode = routing_mode.to_lowercase();
        let valid_mode = if lower_mode.starts_with("global") {
            "global"
        } else if lower_mode.starts_with("direct") {
            "direct"
        } else {
            "rule"
        };
        let group_names = Self::get_select_group_names();

        let client = reqwest::Client::builder()
            .no_proxy()
            .timeout(std::time::Duration::from_millis(1200))
            .build()
            .map_err(|e| format!("HTTP Client 建立失敗: {}", e))?;

        // 1. PATCH /configs 輕量更新路由模式 (不重載 GeoDB)
        let _ = client
            .patch("http://127.0.0.1:9090/configs")
            .header("Authorization", format!("Bearer {}", secret))
            .json(&serde_json::json!({ "mode": valid_mode }))
            .send()
            .await;

        // 2. 並發 PUT /proxies/{group} 切換所有 select 策略組指標
        let mut futs = Vec::with_capacity(group_names.len());
        for group in group_names {
            let c = client.clone();
            let s = secret.to_string();
            let n = node_name.clone();
            let encoded = urlencoding_encode(&group);
            let url = format!("http://127.0.0.1:9090/proxies/{}", encoded);
            futs.push(async move {
                match c
                    .put(&url)
                    .header("Authorization", format!("Bearer {}", s))
                    .json(&serde_json::json!({ "name": n }))
                    .send()
                    .await
                {
                    Ok(resp) => resp.status().is_success(),
                    Err(_) => false,
                }
            });
        }
        let results = futures::future::join_all(futs).await;
        let any_ok = results.into_iter().any(|ok| ok);

        // 3. DELETE http://127.0.0.1:9090/connections 立即斬斷舊出口長連線
        let _ = client
            .delete("http://127.0.0.1:9090/connections")
            .header("Authorization", format!("Bearer {}", secret))
            .send()
            .await;

        if any_ok {
            Ok(())
        } else {
            Err("指標切換未命中任何策略組".to_string())
        }
    }

    fn indent_yaml(val: &Value, indent: usize) -> String {
        let raw = serde_yaml::to_string(val).unwrap_or_default();
        let pad = " ".repeat(indent);
        raw.lines()
            .filter(|l| !l.starts_with("---"))
            .map(|l| format!("{}{}", pad, l))
            .collect::<Vec<_>>()
            .join("\n")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE_YAML: &str = r#"
proxies:
  - name: "🇭🇰 香港 01 | 專線"
    type: vmess
    server: 1.2.3.4
    port: 443
    uuid: "a1b2c3d4-e5f6-7890-abcd-ef1234567890"
  - name: "🇯🇵 日本 02 | 影音"
    type: trojan
    server: 5.6.7.8
    port: 443
    password: "secret_trojan_password"
proxy-groups:
  - name: "天河網絡"
    type: select
    proxies:
      - "🇭🇰 香港 01 | 專線"
      - "🇯🇵 日本 02 | 影音"
      - DIRECT
rules:
  - DOMAIN-SUFFIX,google.com,天河網絡
  - MATCH,DIRECT
"#;

    #[test]
    fn test_yaml_engine_parse_and_vault() {
        let _vault_guard = crate::TEST_VAULT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let descriptors = YamlEngine::parse_and_vault(SAMPLE_YAML).expect("Parse should succeed");
        assert_eq!(descriptors.len(), 2);
        assert_eq!(descriptors[0].name, "🇭🇰 香港 01 | 專線");
        assert_eq!(descriptors[0].country_code, "HK");
        assert_eq!(descriptors[1].name, "🇯🇵 日本 02 | 影音");
        assert_eq!(descriptors[1].country_code, "JP");

        let desc_json = serde_json::to_string(&descriptors).unwrap();
        // 驗證 UI 零機密：回傳給 Dart 的資料絕不包含 IP 或密碼/UUID！
        assert!(!desc_json.contains("1.2.3.4"));
        assert!(!desc_json.contains("a1b2c3d4"));
        assert!(!desc_json.contains("secret_trojan_password"));
    }

    #[test]
    fn test_generate_slice_yaml_template_merge() {
        let _vault_guard = crate::TEST_VAULT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _ = YamlEngine::parse_and_vault(SAMPLE_YAML);
        let slice = YamlEngine::generate_slice_yaml(0, "rule", "test_secret").expect("Slice should succeed");
        assert!(slice.contains("mixed-port: 7890"));
        assert!(slice.contains("🇭🇰 香港 01 | 專線"));
        assert!(slice.contains("DOMAIN-SUFFIX,google.com,天河網絡"));
        // 單節點切片驗證：proxies 區塊絕不能包含未選中的第 2 顆節點
        assert!(!slice.contains("🇯🇵 日本 02 | 影音"));
    }

    #[test]
    fn test_generate_pool_yaml_and_select_groups() {
        let _vault_guard = crate::TEST_VAULT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _ = YamlEngine::parse_and_vault(SAMPLE_YAML);
        let pool = YamlEngine::generate_pool_yaml(1, "rule", "test_secret").expect("Pool should succeed");
        assert!(pool.contains("geodata-loader: memconservative"));
        assert!(pool.contains("bind-address: \"127.0.0.1\""));
        assert!(pool.contains("tun:\n  enable: false"));
        assert!(pool.contains("🇭🇰 香港 01 | 專線"));
        assert!(pool.contains("🇯🇵 日本 02 | 影音"));
        let idx_groups = pool.find("proxy-groups:").unwrap();
        let after_groups = &pool[idx_groups..];
        let g_jp = after_groups.find("🇯🇵 日本 02 | 影音").unwrap();
        let g_hk = after_groups.find("🇭🇰 香港 01 | 專線").unwrap();
        assert!(g_jp < g_hk);

        let groups = YamlEngine::get_select_group_names();
        assert!(groups.contains(&"天河網絡".to_string()));
        assert!(groups.contains(&"PROXY".to_string()));
        assert!(groups.contains(&"GLOBAL".to_string()));
    }

    #[test]
    fn test_vendor_fake_ip_filter_and_fallback_filter_normalization() {
        let _vault_guard = crate::TEST_VAULT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let top_ff_yaml = r#"
dns:
  enable: true
  fake-ip-filter:
    - "*"
    - "+.custom.internal"
fallback-filter:
  geoip: true
  geoip-code: CN
proxies:
  - name: "🇭🇰 HK-01"
    type: vless
    server: 198.51.100.1
    port: 443
    uuid: "11111111-2222-3333-4444-555555555555"
"#;
        YamlEngine::parse_and_vault(top_ff_yaml).expect("parse top fallback-filter yaml");
        let out = YamlEngine::generate_pool_yaml(0, "tun:mixed", "sec_test").unwrap();
        assert!(out.contains("tun:\n  enable: true\n  stack: mixed"));
        assert!(out.contains("+.market.xiaomi.com"));
        assert!(out.contains("swscan.apple.com"));
        assert!(out.contains("+.custom.internal"));
        assert!(!out.contains("- \"*\""));
        assert!(out.contains("  fallback-filter:"));
    }

    #[test]
    fn test_dns_listen_binds_loopback_only() {
        let _vault_guard = crate::TEST_VAULT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let with_dns_yaml = r#"
dns:
  enable: true
  listen: 0.0.0.0:1053
proxies:
  - name: "🇭🇰 HK-01"
    type: vless
    server: 198.51.100.1
    port: 443
    uuid: "11111111-2222-3333-4444-555555555555"
"#;
        YamlEngine::parse_and_vault(with_dns_yaml).expect("parse with_dns_yaml");
        let out_with_dns = YamlEngine::generate_pool_yaml(0, "rule", "sec_test").unwrap();
        assert!(out_with_dns.contains("listen: 127.0.0.1:1053"));
        assert!(!out_with_dns.contains("0.0.0.0:1053"));

        let no_dns_yaml = r#"
proxies:
  - name: "🇭🇰 HK-01"
    type: vless
    server: 198.51.100.1
    port: 443
    uuid: "11111111-2222-3333-4444-555555555555"
"#;
        YamlEngine::parse_and_vault(no_dns_yaml).expect("parse no_dns_yaml");
        let out_no_dns = YamlEngine::generate_pool_yaml(0, "rule", "sec_test").unwrap();
        assert!(out_no_dns.contains("listen: 127.0.0.1:1053"));
        assert!(!out_no_dns.contains("0.0.0.0:1053"));
    }
}

fn urlencoding_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}
