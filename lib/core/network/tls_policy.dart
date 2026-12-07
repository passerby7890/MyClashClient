// lib/core/network/tls_policy.dart
import 'dart:io';

/// TLS 安全憑證驗證策略：
/// - 正規網域（DoH、OSS、R2、API 網域）嚴格強制系統 CA 憑證鏈與主機名校驗；
/// - 僅純 IP 字面量裸端點（如自簽 API IP）放行自簽憑證。
class TlsPolicy {
  TlsPolicy._();

  static bool isIpLiteralHost(String host) {
    var clean = host.trim();
    if (clean.startsWith('[') && clean.endsWith(']') && clean.length > 2) {
      clean = clean.substring(1, clean.length - 1);
    }
    return InternetAddress.tryParse(clean) != null;
  }

  /// 建立直連且僅允許純 IP 端點自簽憑證之 HttpClient
  static HttpClient createApiDirectClient() {
    final client = HttpClient();
    client.findProxy = (uri) => 'DIRECT';
    client.badCertificateCallback =
        (X509Certificate cert, String host, int port) => isIpLiteralHost(host);
    return client;
  }

  /// 建立強制系統 CA 校驗（零 badCertificateCallback 放行）的直連 HttpClient
  static HttpClient createVerifiedDirectClient() {
    final client = HttpClient();
    client.findProxy = (uri) => 'DIRECT';
    return client;
  }
}
