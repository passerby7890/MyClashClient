// rust_core/src/net_racer/doh_wire.rs
// 零依賴 RFC 8484 Wireformat (application/dns-message) TXT 查詢編解碼與純 IP DoH 請求器

use std::collections::HashSet;

pub const MAX_DNS_PACKET_BYTES: usize = 16384;
const MAX_COMPRESSION_JUMPS: usize = 16;

/// 建構最小 RFC 1035 / RFC 8484 TXT 查詢二進位封包 (Query ID = 0x0000, RD = 1)
pub fn build_txt_query_packet(domain: &str) -> Result<Vec<u8>, String> {
    let clean = domain.trim().trim_end_matches('.');
    if clean.is_empty() || clean.len() > 253 {
        return Err("DoH Wire: 網域長度無效".to_string());
    }

    let mut packet = Vec::with_capacity(18 + clean.len());
    packet.extend_from_slice(&[
        0x00, 0x00,
        0x01, 0x00,
        0x00, 0x01,
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
    ]);

    for label in clean.split('.') {
        let bytes = label.as_bytes();
        if bytes.is_empty() || bytes.len() > 63 {
            return Err("DoH Wire: 網域標籤長度無效".to_string());
        }
        packet.push(bytes.len() as u8);
        packet.extend_from_slice(bytes);
    }
    packet.push(0x00);

    packet.extend_from_slice(&[0x00, 0x10, 0x00, 0x01]);
    Ok(packet)
}

#[inline]
fn read_u16_be(buf: &[u8], off: usize) -> Result<u16, String> {
    if off + 2 > buf.len() {
        return Err("DoH Wire: 讀取 u16 越界".to_string());
    }
    Ok(u16::from_be_bytes([buf[off], buf[off + 1]]))
}

/// 跳過壓縮 DNS 名稱並防範 0xC0 壓縮指標循環與越界攻擊
fn skip_dns_name(packet: &[u8], start_offset: usize) -> Result<usize, String> {
    if start_offset >= packet.len() {
        return Err("DoH Wire: 名稱偏移量越界".to_string());
    }

    let mut cur = start_offset;
    let mut jumps = 0usize;
    let mut visited_ptrs: HashSet<usize> = HashSet::new();
    let mut jumped = false;
    let mut end_offset = 0usize;

    loop {
        if cur >= packet.len() {
            return Err("DoH Wire: DNS 名稱截斷".to_string());
        }

        let len_byte = packet[cur];
        if len_byte == 0 {
            if !jumped {
                end_offset = cur + 1;
            }
            return Ok(end_offset);
        }

        let tag = len_byte & 0xC0;
        if tag == 0xC0 {
            if cur + 1 >= packet.len() {
                return Err("DoH Wire: 壓縮指標截斷".to_string());
            }
            let ptr = (((len_byte & 0x3F) as usize) << 8) | (packet[cur + 1] as usize);
            if ptr >= packet.len() || !visited_ptrs.insert(ptr) {
                return Err("DoH Wire: 偵測到惡意或無效壓縮指標循環".to_string());
            }
            if !jumped {
                end_offset = cur + 2;
                jumped = true;
            }
            cur = ptr;
            jumps += 1;
            if jumps > MAX_COMPRESSION_JUMPS {
                return Err("DoH Wire: 壓縮指標跳轉超過上限".to_string());
            }
        } else if tag != 0 {
            return Err("DoH Wire: 保留之無效標籤類型".to_string());
        } else {
            let label_len = len_byte as usize;
            cur = cur
                .checked_add(1 + label_len)
                .ok_or_else(|| "DoH Wire: 偏移量溢位".to_string())?;
            if cur > packet.len() {
                return Err("DoH Wire: DNS 標籤超出封包邊界".to_string());
            }
        }
    }
}

/// 解析 RFC 8484 二進位 DNS 回應封包，拼接多段 >255B TXT RDATA 並返回全部 TXT 紀錄
pub fn parse_txt_response_packet(packet: &[u8]) -> Result<Vec<String>, String> {
    if packet.len() < 12 || packet.len() > MAX_DNS_PACKET_BYTES {
        return Err(format!("DoH Wire: 回應封包長度異常 ({} bytes)", packet.len()));
    }

    let flags = read_u16_be(packet, 2)?;
    if (flags & 0x8000) == 0 {
        return Err("DoH Wire: 非 DNS 回應封包 (QR=0)".to_string());
    }
    let rcode = flags & 0x000F;
    if rcode != 0 {
        return Err(format!("DoH Wire: DNS RCODE 錯誤 ({})", rcode));
    }
    if (flags & 0x0200) != 0 {
        return Err("DoH Wire: 回應遭截斷 (TC=1)".to_string());
    }

    let qdcount = read_u16_be(packet, 4)? as usize;
    let ancount = read_u16_be(packet, 6)? as usize;

    let mut offset = 12usize;
    for _ in 0..qdcount {
        offset = skip_dns_name(packet, offset)?;
        if offset + 4 > packet.len() {
            return Err("DoH Wire: Question 區段截斷".to_string());
        }
        offset += 4;
    }

    let mut records = Vec::new();
    for _ in 0..ancount {
        offset = skip_dns_name(packet, offset)?;
        if offset + 10 > packet.len() {
            return Err("DoH Wire: Answer RR 標頭截斷".to_string());
        }
        let rtype = read_u16_be(packet, offset)?;
        let rclass = read_u16_be(packet, offset + 2)?;
        let rdlength = read_u16_be(packet, offset + 8)? as usize;
        offset += 10;

        if offset + rdlength > packet.len() {
            return Err("DoH Wire: Answer RDATA 超出封包邊界".to_string());
        }
        let rdata = &packet[offset..offset + rdlength];
        offset += rdlength;

        if rtype == 16 && rclass == 1 {
            let mut pos = 0usize;
            let mut joined = Vec::with_capacity(rdlength);
            while pos < rdata.len() {
                let seg_len = rdata[pos] as usize;
                pos += 1;
                if pos + seg_len > rdata.len() {
                    return Err("DoH Wire: TXT RDATA 分段長度異常".to_string());
                }
                joined.extend_from_slice(&rdata[pos..pos + seg_len]);
                pos += seg_len;
            }
            if let Ok(txt) = String::from_utf8(joined) {
                let trimmed = txt.trim();
                if !trimmed.is_empty() {
                    records.push(trimmed.to_string());
                }
            }
        }
    }

    if records.is_empty() {
        return Err("DoH Wire: 回應中未包含有效 TXT 紀錄".to_string());
    }
    Ok(records)
}

/// 以標準 POST /dns-query 發起 RFC 8484 Wireformat TXT 查詢
pub async fn query_wire_doh(
    client: &reqwest::Client,
    endpoint: &str,
    domain: &str,
    user_agent: &str,
) -> Result<Vec<String>, String> {
    let query_bytes = build_txt_query_packet(domain)?;
    let resp = client
        .post(endpoint)
        .header("Content-Type", "application/dns-message")
        .header("Accept", "application/dns-message")
        .header("User-Agent", user_agent)
        .body(query_bytes)
        .send()
        .await
        .map_err(|e| format!("DoH Wire 請求失敗: {}", e))?;

    if !resp.status().is_success() {
        return Err(format!("DoH Wire HTTP 狀態碼異常: {}", resp.status()));
    }

    if let Some(len) = resp.content_length() {
        if len > MAX_DNS_PACKET_BYTES as u64 {
            return Err("DoH Wire Content-Length 超出 16KB 上限".to_string());
        }
    }

    let body = resp
        .bytes()
        .await
        .map_err(|e| format!("DoH Wire 讀取封包失敗: {}", e))?;

    parse_txt_response_packet(&body)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_txt_rdata(data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        for chunk in data.chunks(255) {
            out.push(chunk.len() as u8);
            out.extend_from_slice(chunk);
        }
        out
    }

    #[test]
    fn test_wire_query_and_multichunk_txt_stitching() {
        let q = build_txt_query_packet("cfg.0n21.com").expect("build query");
        assert_eq!(&q[0..2], &[0x00, 0x00]);
        assert_eq!(&q[2..4], &[0x01, 0x00]);
        assert_eq!(&q[q.len() - 4..], &[0x00, 0x10, 0x00, 0x01]);

        let big_txt = format!("{}{}{}", "A".repeat(255), "B".repeat(255), "C".repeat(514));
        let rdata_big = encode_txt_rdata(big_txt.as_bytes());
        let rdata_spf = encode_txt_rdata(b"v=spf1 -all");

        let mut resp = vec![
            0x00, 0x00, 0x81, 0x80,
            0x00, 0x01,
            0x00, 0x03,
            0x00, 0x00, 0x00, 0x00,
        ];
        resp.extend_from_slice(&q[12..]);
        resp.extend_from_slice(&[0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0, 0, 0, 60, 0, 4, 1, 2, 3, 4]);
        resp.extend_from_slice(&[0xC0, 0x0C, 0x00, 0x10, 0x00, 0x01, 0, 0, 0, 60]);
        resp.extend_from_slice(&(rdata_spf.len() as u16).to_be_bytes());
        resp.extend_from_slice(&rdata_spf);
        resp.extend_from_slice(&[0xC0, 0x0C, 0x00, 0x10, 0x00, 0x01, 0, 0, 0, 60]);
        resp.extend_from_slice(&(rdata_big.len() as u16).to_be_bytes());
        resp.extend_from_slice(&rdata_big);

        let parsed = parse_txt_response_packet(&resp).expect("parse multi-chunk TXT");
        assert_eq!(parsed.len(), 2);
        assert_eq!(parsed[0], "v=spf1 -all");
        assert_eq!(parsed[1], big_txt);
    }

    #[test]
    fn test_reject_compression_pointer_loop_and_oversized() {
        let mut cyc = vec![0x00, 0x00, 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00];
        cyc.extend_from_slice(&[0xC0, 0x0C, 0x00, 0x10, 0x00, 0x01]);
        assert!(parse_txt_response_packet(&cyc).is_err());

        let mut chain = vec![0x00, 0x00, 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00];
        let base = chain.len();
        for i in 0..18 {
            let target = (base + (i + 1) * 2) as u16;
            let ptr = 0xC000u16 | target;
            chain.extend_from_slice(&ptr.to_be_bytes());
        }
        chain.extend_from_slice(&[0x00, 0x00, 0x10, 0x00, 0x01]);
        assert!(parse_txt_response_packet(&chain).is_err());

        let oversized = vec![0u8; MAX_DNS_PACKET_BYTES + 1];
        assert!(parse_txt_response_packet(&oversized).is_err());
    }
}
