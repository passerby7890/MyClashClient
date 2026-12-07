// lib/infrastructure/config/doh_resolver.dart

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import '../../core/constants/app_constants.dart';
import '../../core/network/tls_policy.dart';
import '../../core/utils/error_sanitizer.dart';

/// DoH 解析異常類別 (零敏感端點暴露)
class DohResolveException implements Exception {
  final String message;
  final dynamic cause;
  DohResolveException(this.message, [this.cause]);

  @override
  String toString() => 'DohResolveException: $message';
}

/// DNS over HTTPS (DoH) 多級容災解析器 (v3.5.0)
/// 支援 RFC 8484 Wireformat 二進位查詢、獨立單端點容錯隔離與多 TXT 紀錄切分
class DohResolver {
  final http.Client _client;
  final int timeoutMs;

  DohResolver({
    http.Client? client,
    this.timeoutMs = AppConstants.dohTimeoutMs,
  }) : _client = client ?? _createDirectClient();

  /// DoH 端點強制系統 CA 憑證鏈校驗 (嚴禁忽略無效憑證)
  static http.Client _createDirectClient() {
    if (kIsWeb) return http.Client();
    return IOClient(TlsPolicy.createVerifiedDirectClient());
  }

  /// 建構 RFC 8484 / RFC 1035 TXT DNS Wireformat 請求封包 (ID=0, RD=1, QTYPE=16, QCLASS=1)
  static Uint8List buildWireTxtQuery(String domain) {
    final clean = domain.trim().replaceAll(RegExp(r'\.+$'), '');
    if (clean.isEmpty || clean.length > 253) {
      throw DohResolveException('DNS 查詢網域名稱長度無效');
    }
    final out = BytesBuilder(copy: false);
    // Header: ID=0x0000, Flags=0x0100 (RD=1), QDCOUNT=1, AN=0, NS=0, AR=0
    out.add(const [0x00, 0x00, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
    for (final label in clean.split('.')) {
      final bytes = ascii.encode(label);
      if (bytes.isEmpty || bytes.length > 63) {
        throw DohResolveException('DNS 標籤長度無效');
      }
      out.addByte(bytes.length);
      out.add(bytes);
    }
    out.addByte(0); // root label
    // QTYPE = 16 (TXT), QCLASS = 1 (IN)
    out.add(const [0x00, 0x10, 0x00, 0x01]);
    return out.toBytes();
  }

  static int _skipDnsName(Uint8List packet, int startOffset) {
    if (startOffset < 0 || startOffset >= packet.length) {
      throw DohResolveException('DNS 名稱偏移越界');
    }
    int cur = startOffset;
    int jumps = 0;
    bool jumped = false;
    int endOffset = 0;
    final seenOffsets = <int>{};

    while (true) {
      if (cur >= packet.length) {
        throw DohResolveException('DNS 名稱截斷');
      }
      final len = packet[cur];
      if (len == 0) {
        if (!jumped) {
          endOffset = cur + 1;
        }
        return endOffset;
      }
      if ((len & 0xC0) == 0xC0) {
        if (cur + 1 >= packet.length) {
          throw DohResolveException('DNS 壓縮指標截斷');
        }
        final ptr = ((len & 0x3F) << 8) | packet[cur + 1];
        if (ptr >= packet.length || seenOffsets.contains(ptr)) {
          throw DohResolveException('DNS 壓縮指標無效或存在循環');
        }
        seenOffsets.add(ptr);
        if (!jumped) {
          endOffset = cur + 2;
          jumped = true;
        }
        cur = ptr;
        jumps++;
        if (jumps > 16) {
          throw DohResolveException('DNS 壓縮指標跳轉超過安全上限');
        }
      } else if ((len & 0xC0) != 0) {
        throw DohResolveException('不支援的 DNS 標籤類型');
      } else {
        cur += 1 + len;
        if (cur > packet.length) {
          throw DohResolveException('DNS 標籤超出封包邊界');
        }
      }
    }
  }

  /// 解析 RFC 8484 Wireformat 回應，為每筆獨立 TXT 紀錄拼合片段後回傳清單
  static List<String> parseWireTxtRecords(Uint8List packet) {
    if (packet.length < 12 || packet.length > 16384) {
      throw DohResolveException('DNS Wireformat 封包大小異常');
    }
    final flags = (packet[2] << 8) | packet[3];
    if ((flags & 0x8000) == 0) {
      throw DohResolveException('非合法 DNS 回應封包');
    }
    if ((flags & 0x000F) != 0) {
      throw DohResolveException('DNS 查詢回應錯誤狀態碼: ${flags & 0x000F}');
    }
    if ((flags & 0x0200) != 0) {
      throw DohResolveException('DNS 回應遭截斷 (TC=1)');
    }

    final qdCount = (packet[4] << 8) | packet[5];
    final anCount = (packet[6] << 8) | packet[7];

    int offset = 12;
    for (int i = 0; i < qdCount; i++) {
      offset = _skipDnsName(packet, offset);
      if (offset + 4 > packet.length) {
        throw DohResolveException('DNS Question 區段截斷');
      }
      offset += 4;
    }

    final records = <String>[];
    for (int i = 0; i < anCount; i++) {
      offset = _skipDnsName(packet, offset);
      if (offset + 10 > packet.length) {
        throw DohResolveException('DNS Answer RR 標頭截斷');
      }
      final rType = (packet[offset] << 8) | packet[offset + 1];
      final rClass = (packet[offset + 2] << 8) | packet[offset + 3];
      final rdLen = (packet[offset + 8] << 8) | packet[offset + 9];
      offset += 10;

      if (offset + rdLen > packet.length) {
        throw DohResolveException('DNS Answer RR RDATA 越界');
      }

      if (rType == 16 && rClass == 1) {
        int pos = offset;
        final end = offset + rdLen;
        final chunks = BytesBuilder(copy: false);
        while (pos < end) {
          final segLen = packet[pos];
          pos++;
          if (pos + segLen > end) {
            throw DohResolveException('DNS TXT 片段長度不合規');
          }
          chunks.add(packet.sublist(pos, pos + segLen));
          pos += segLen;
        }
        final decoded = utf8.decode(chunks.toBytes()).trim();
        if (decoded.isNotEmpty) {
          records.add(decoded);
        }
      }
      offset += rdLen;
    }

    if (records.isEmpty) {
      throw DohResolveException('DNS Wireformat 回應未含有效 TXT 紀錄');
    }
    return records;
  }

  /// 解析 JSON DoH Answer 結構，維持每筆 TXT 紀錄獨立性 (避免與 SPF 紀錄混接損毀)
  static List<String> parseJsonTxtRecords(Map<String, dynamic> jsonBody) {
    final answers = jsonBody['Answer'] as List<dynamic>?;
    if (answers == null || answers.isEmpty) {
      throw DohResolveException('DNS 回應中未包含 Answer 記錄');
    }

    final records = <String>[];
    for (final ans in answers) {
      if (ans is Map && ans['type'] == 16) {
        final rawData = ans['data']?.toString() ?? '';
        final cleaned = rawData
            .replaceAll('"', '')
            .replaceAll("'", '')
            .trim();
        if (cleaned.isNotEmpty) {
          records.add(cleaned);
        }
      }
    }

    if (records.isEmpty) {
      throw DohResolveException('未找到有效的 TXT 記錄資料');
    }
    return records;
  }

  /// 並行競速執行多個 DoH 查詢任務，單一端點逾時或握手異常完全隔離，以最快有效結果為準
  Future<List<String>> _raceRecordQueries(
    List<Future<List<String>> Function()> queryTasks,
  ) {
    final completer = Completer<List<String>>();
    int pending = queryTasks.length;

    if (pending == 0) {
      completer.completeError(DohResolveException('DoH 查詢端點清單為空'));
      return completer.future;
    }

    for (final task in queryTasks) {
      Future<List<String>>.sync(task).then((records) {
        if (!completer.isCompleted && records.isNotEmpty) {
          completer.complete(records);
        }
      }).catchError((_) {
        // 單一 DoH 端點容錯隔離，不中斷其他存活端點
      }).whenComplete(() {
        pending--;
        if (pending == 0 && !completer.isCompleted) {
          completer.completeError(
            DohResolveException('並行 DoH 查詢皆未連通'),
          );
        }
      });
    }

    return completer.future;
  }

  /// 多級 DoH 並行競速查詢，回傳獨立 TXT 紀錄清單
  /// 梯隊 1 (境內極速純 IP Wireformat + 域內 DoH)：223.5.5.5 / 223.6.6.6 / 1.12.12.12 / 120.53.53.53 + 域名端點
  /// 梯隊 2 (境外純 IP Wireformat + 公共 DoH)：1.1.1.1 / 8.8.8.8 + 域名端點
  Future<List<String>> resolveTxtRecordsMultiLevel(String domain) async {
    try {
      final records = await _raceRecordQueries([
        () => _queryWireEndpoint(AppConstants.aliyunIpDohEndpoint, domain),
        () => _queryWireEndpoint(AppConstants.aliyunIpBackupDohEndpoint, domain),
        () => _queryWireEndpoint(AppConstants.tencentIpDohEndpoint, domain),
        () => _queryWireEndpoint(AppConstants.tencentIpBackupDohEndpoint, domain),
        () => _queryJsonEndpointRecords(AppConstants.aliyunDohEndpoint, domain),
        () => _queryJsonEndpointRecords(AppConstants.tencentDohEndpoint, domain),
      ]);
      if (records.isNotEmpty) {
        return records;
      }
    } catch (_) {
      SafeLog.d('[DoH] 第一梯隊查詢未命中，切換至第二梯隊備援');
    }

    try {
      final records = await _raceRecordQueries([
        () => _queryWireEndpoint(AppConstants.cloudflareIpDohEndpoint, domain),
        () => _queryWireEndpoint(AppConstants.googleIpDohEndpoint, domain),
        () => _queryJsonEndpointRecords(AppConstants.cloudflareDohEndpoint, domain),
        () => _queryJsonEndpointRecords(AppConstants.googleDohEndpoint, domain),
      ]);
      if (records.isNotEmpty) {
        return records;
      }
    } catch (_) {
      SafeLog.d('[DoH] 第二梯隊查詢未命中，啟用內建安全兜底');
    }

    throw DohResolveException('所有 DoH 查詢渠道皆失敗，請使用兜底配置。');
  }

  /// 相容介面：執行多級備援 DoH 查詢獲取單一主要 TXT 記錄字串
  Future<String> resolveTxtMultiLevel(String domain) async {
    final records = await resolveTxtRecordsMultiLevel(domain);
    // 若網域同時掛載 SPF 與設定 TXT，優先挑選非 SPF 的資料紀錄
    for (final rec in records) {
      if (!rec.toLowerCase().startsWith('v=spf')) {
        return rec;
      }
    }
    return records.first;
  }

  Future<List<String>> _queryWireEndpoint(String endpoint, String domain) async {
    final wireQuery = buildWireTxtQuery(domain);
    final uri = Uri.parse(endpoint);
    final response = await _client
        .post(
          uri,
          headers: const {
            'Content-Type': 'application/dns-message',
            'Accept': 'application/dns-message',
          },
          body: wireQuery,
        )
        .timeout(Duration(milliseconds: timeoutMs));

    if (response.statusCode != 200) {
      throw DohResolveException('DoH 回應狀態碼非 200: ${response.statusCode}');
    }

    final ct = (response.headers['content-type'] ?? '').toLowerCase();
    final trimmed = response.body.trimLeft();
    if (ct.contains('json') || trimmed.startsWith('{')) {
      final data = json.decode(response.body) as Map<String, dynamic>;
      return parseJsonTxtRecords(data);
    }

    return parseWireTxtRecords(response.bodyBytes);
  }

  Future<List<String>> _queryJsonEndpointRecords(
    String endpoint,
    String domain, {
    bool sendAcceptHeader = true,
  }) async {
    final uri = Uri.parse(endpoint).replace(
      queryParameters: {
        'name': domain,
        'type': 'TXT',
      },
    );

    final response = await _client
        .get(
          uri,
          headers: sendAcceptHeader
              ? const {'Accept': 'application/dns-json'}
              : null,
        )
        .timeout(Duration(milliseconds: timeoutMs));

    if (response.statusCode != 200) {
      throw DohResolveException('DoH 回應狀態碼非 200: ${response.statusCode}');
    }

    final ct = (response.headers['content-type'] ?? '').toLowerCase();
    if (ct.contains('dns-message')) {
      return parseWireTxtRecords(response.bodyBytes);
    }
    final data = json.decode(response.body) as Map<String, dynamic>;
    return parseJsonTxtRecords(data);
  }

  /// 透過純 IP DoH 端點查詢 TXT 記錄 (RFC 8484 Wireformat，零系統 DNS 依賴)
  Future<String> queryAliyunIpDoh(String domain) async =>
      (await _queryWireEndpoint(AppConstants.aliyunIpDohEndpoint, domain)).first;

  Future<String> queryAliyunIpBackupDoh(String domain) async =>
      (await _queryWireEndpoint(AppConstants.aliyunIpBackupDohEndpoint, domain)).first;

  Future<String> queryTencentIpDoh(String domain) async =>
      (await _queryWireEndpoint(AppConstants.tencentIpDohEndpoint, domain)).first;

  Future<String> queryTencentIpBackupDoh(String domain) async =>
      (await _queryWireEndpoint(AppConstants.tencentIpBackupDohEndpoint, domain)).first;

  Future<String> queryCloudflareIpDoh(String domain) async =>
      (await _queryWireEndpoint(AppConstants.cloudflareIpDohEndpoint, domain)).first;

  Future<String> queryGoogleIpDoh(String domain) async =>
      (await _queryWireEndpoint(AppConstants.googleIpDohEndpoint, domain)).first;

  /// 透過域名 JSON DoH 端點查詢 TXT 記錄
  Future<String> queryTencentDoh(String domain) async =>
      (await _queryJsonEndpointRecords(AppConstants.tencentDohEndpoint, domain)).first;

  Future<String> queryAliyunDoh(String domain) async =>
      (await _queryJsonEndpointRecords(AppConstants.aliyunDohEndpoint, domain)).first;

  Future<String> queryCloudflareDoh(String domain) async =>
      (await _queryJsonEndpointRecords(AppConstants.cloudflareDohEndpoint, domain)).first;

  Future<String> queryGoogleDoh(String domain) async =>
      (await _queryJsonEndpointRecords(
        AppConstants.googleDohEndpoint,
        domain,
        sendAcceptHeader: false,
      )).first;
}
