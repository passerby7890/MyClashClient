// lib/core/crypto/config_signature_verifier.dart
// 純 Dart RFC 8785 (JCS) 規範化與 RFC 8032 Ed25519 配置驗簽引擎（零新增 pubspec 依賴）

import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../constants/app_constants.dart';

class ConfigSignatureVerifier {
  ConfigSignatureVerifier._();

  static const int _xorMask = 0x5A;
  // XOR 0x5A obfuscated domain separation prefix
  static const List<int> _encDomainPrefix = [
    46, 51, 59, 52, 50, 63, 119, 57, 53, 52, 60, 51, 61, 119, 44, 107, 80
  ];
  static String get domainPrefix =>
      String.fromCharCodes(_encDomainPrefix.map((b) => b ^ _xorMask));

  // Curve25519 / Ed25519 常數 (RFC 8032 Section 5.1)
  static final BigInt _p = (BigInt.one << 255) - BigInt.from(19);
  static final BigInt _l = (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');
  static final BigInt _d = BigInt.parse(
      '37095705934669439343138083508754565189542113879843219016388785533085940283555');
  static final BigInt _i = BigInt.parse(
      '19681161376707505956807079304988542015446066515923890162744021073123829784752');
  static final BigInt _bx = BigInt.parse(
      '15112221349535400772501151409588531511454012693041857206046113283949847762202');
  static final BigInt _by = BigInt.parse(
      '46316835694926478169428394003475163141307993866256225615783033603165251855960');
  static final BigInt _pMinus5Div8 = (_p - BigInt.from(5)) >> 3;

  static final _ExtPoint _basePoint = _ExtPoint(
    _bx,
    _by,
    BigInt.one,
    (_bx * _by) % _p,
  );
  static final _ExtPoint _identityPoint = _ExtPoint(
    BigInt.zero,
    BigInt.one,
    BigInt.one,
    BigInt.zero,
  );

  /// 依 kid 查找編譯期混淆存儲之 32-byte Ed25519 公鑰
  static Uint8List? getPublicKeyBytes(String kid) {
    final String b64;
    switch (kid.trim()) {
      case 'k1':
        b64 = AppConstants.ed25519PublicKeyK1;
        break;
      case 'k2':
        b64 = AppConstants.ed25519PublicKeyK2;
        break;
      default:
        return null;
    }
    try {
      final decoded = base64.decode(b64.trim());
      if (decoded.length != 32) return null;
      return Uint8List.fromList(decoded);
    } catch (_) {
      return null;
    }
  }

  /// 嚴格 RFC 8785 JCS 序列化並移除根層 sig/signature 欄位（Schema 嚴禁浮點數）
  static String canonicalizeJcsWithoutSig(Map<String, dynamic> root) {
    final buf = StringBuffer();
    _writeJcsValue(root, true, buf);
    return buf.toString();
  }

  static void _writeJcsValue(dynamic value, bool isRoot, StringBuffer buf) {
    if (value == null) {
      buf.write('null');
      return;
    }
    if (value is bool) {
      buf.write(value ? 'true' : 'false');
      return;
    }
    if (value is int) {
      buf.write(value.toString());
      return;
    }
    if (value is double) {
      throw const FormatException('JCS Schema 嚴禁浮點數欄位');
    }
    if (value is String) {
      buf.write(json.encode(value));
      return;
    }
    if (value is List) {
      buf.write('[');
      for (int i = 0; i < value.length; i++) {
        if (i > 0) buf.write(',');
        _writeJcsValue(value[i], false, buf);
      }
      buf.write(']');
      return;
    }
    if (value is Map) {
      final entries = <MapEntry<String, dynamic>>[];
      for (final e in value.entries) {
        final key = e.key.toString();
        if (isRoot && (key == 'sig' || key == 'signature')) {
          continue;
        }
        entries.add(MapEntry(key, e.value));
      }
      // Dart String.compareTo 依 UTF-16 code units 排序，完全對齊 RFC 8785
      entries.sort((a, b) => a.key.compareTo(b.key));
      buf.write('{');
      for (int i = 0; i < entries.length; i++) {
        if (i > 0) buf.write(',');
        buf.write(json.encode(entries[i].key));
        buf.write(':');
        _writeJcsValue(entries[i].value, false, buf);
      }
      buf.write('}');
      return;
    }
    throw FormatException('JCS 不支援的型別: ${value.runtimeType}');
  }

  /// 驗證動態配置 Map 的 Ed25519 簽章與單調遞增 config_rev 水位
  /// 通過則回傳 config_rev；任何異常、未簽章或回滾降級一律拋出 FormatException
  static int verifyConfigMap(
    Map<String, dynamic> configMap, {
    int minConfigRev = 0,
  }) {
    final effectiveFloor =
        minConfigRev > AppConstants.minConfigRev ? minConfigRev : AppConstants.minConfigRev;

    final rawRev = configMap['config_rev'];
    if (rawRev is! int) {
      throw const FormatException('配置缺少整數型 config_rev 欄位');
    }
    if (rawRev < effectiveFloor) {
      throw FormatException(
          '偵測到配置版號回滾降級 (config_rev=$rawRev < floor=$effectiveFloor)');
    }

    final kid = configMap['kid']?.toString().trim() ?? '';
    if (kid.isEmpty) {
      throw const FormatException('配置缺少 kid 金鑰識別碼');
    }
    final pubKey = getPublicKeyBytes(kid);
    if (pubKey == null) {
      throw FormatException('未知或已撤銷的簽章 kid: $kid');
    }

    final sigStr = (configMap['sig'] ?? configMap['signature'])?.toString().trim() ?? '';
    if (sigStr.isEmpty) {
      throw const FormatException('配置缺少 Ed25519 sig 簽章');
    }

    Uint8List sigBytes;
    try {
      sigBytes = Uint8List.fromList(base64.decode(sigStr));
    } catch (_) {
      throw const FormatException('簽章 Base64 格式錯誤');
    }
    if (sigBytes.length != 64) {
      throw FormatException('Ed25519 簽章長度無效: ${sigBytes.length}');
    }

    final canonical = canonicalizeJcsWithoutSig(configMap);
    final msgBytes = Uint8List.fromList(
      utf8.encode(domainPrefix) + utf8.encode(canonical),
    );

    if (!verifyEd25519(pubKey, msgBytes, sigBytes)) {
      throw const FormatException('Ed25519 簽章校驗失敗（疑似遭竄改或偽造）');
    }
    return rawRev;
  }

  /// 純 Dart RFC 8032 Ed25519 驗簽 ([8][S]B == [8]R + [8][h]A)
  static bool verifyEd25519(
    Uint8List publicKey,
    Uint8List message,
    Uint8List signature,
  ) {
    if (publicKey.length != 32 || signature.length != 64) return false;

    final aPt = _decodePoint(publicKey);
    if (aPt == null) return false;

    final rBytes = signature.sublist(0, 32);
    final rPt = _decodePoint(rBytes);
    if (rPt == null) return false;

    final s = _fromBytesLE(signature.sublist(32, 64));
    if (s >= _l) return false;

    final digest = sha512.convert(<int>[...rBytes, ...publicKey, ...message]).bytes;
    final h = _fromBytesLE(digest) % _l;

    final lhs = _scalarMult(_basePoint, s);
    final rhs = _pointAdd(rPt, _scalarMult(aPt, h));

    final lhs8 = _pointDouble(_pointDouble(_pointDouble(lhs)));
    final rhs8 = _pointDouble(_pointDouble(_pointDouble(rhs)));
    return _pointsEqual(lhs8, rhs8);
  }

  static BigInt _mod(BigInt x) {
    final r = x % _p;
    return r.isNegative ? r + _p : r;
  }

  static BigInt _fromBytesLE(List<int> bytes) {
    var res = BigInt.zero;
    for (int i = bytes.length - 1; i >= 0; i--) {
      res = (res << 8) | BigInt.from(bytes[i] & 0xFF);
    }
    return res;
  }

  static _ExtPoint? _decodePoint(Uint8List raw) {
    if (raw.length != 32) return null;
    final copy = Uint8List.fromList(raw);
    final signBit = (copy[31] >> 7) & 1;
    copy[31] &= 0x7F;
    final y = _fromBytesLE(copy);
    if (y >= _p) return null;

    final y2 = (y * y) % _p;
    final u = _mod(y2 - BigInt.one);
    final v = _mod(_d * y2 + BigInt.one);

    final v3 = (v * v * v) % _p;
    final v7 = (v3 * v3 * v) % _p;
    final uv7 = (u * v7) % _p;
    var x = (u * v3 * uv7.modPow(_pMinus5Div8, _p)) % _p;

    final check = (v * x * x) % _p;
    if (check != u) {
      if (check == _mod(-u)) {
        x = (x * _i) % _p;
      } else {
        return null;
      }
    }
    if (x == BigInt.zero && signBit == 1) return null;
    if ((x.isOdd ? 1 : 0) != signBit) {
      x = _p - x;
    }
    return _ExtPoint(x, y, BigInt.one, (x * y) % _p);
  }

  static _ExtPoint _pointAdd(_ExtPoint p1, _ExtPoint p2) {
    final a = _mod((p1.y - p1.x) * (p2.y - p2.x));
    final b = _mod((p1.y + p1.x) * (p2.y + p2.x));
    final c = _mod(BigInt.two * p1.t * p2.t * _d);
    final d = _mod(BigInt.two * p1.z * p2.z);
    final e = _mod(b - a);
    final f = _mod(d - c);
    final g = _mod(d + c);
    final h = _mod(b + a);
    return _ExtPoint(
      (e * f) % _p,
      (g * h) % _p,
      (f * g) % _p,
      (e * h) % _p,
    );
  }

  static _ExtPoint _pointDouble(_ExtPoint pt) {
    final a = (pt.x * pt.x) % _p;
    final b = (pt.y * pt.y) % _p;
    final c = (BigInt.two * pt.z * pt.z) % _p;
    final h = (a + b) % _p;
    final xy = (pt.x + pt.y) % _p;
    final e = _mod(h - (xy * xy) % _p);
    final g = _mod(a - b);
    final f = _mod(c + g);
    return _ExtPoint(
      (e * f) % _p,
      (g * h) % _p,
      (f * g) % _p,
      (e * h) % _p,
    );
  }

  static _ExtPoint _scalarMult(_ExtPoint pt, BigInt k) {
    var q = _identityPoint;
    var p = pt;
    var scalar = k;
    while (scalar > BigInt.zero) {
      if (scalar.isOdd) {
        q = _pointAdd(q, p);
      }
      p = _pointDouble(p);
      scalar >>= 1;
    }
    return q;
  }

  static bool _pointsEqual(_ExtPoint p1, _ExtPoint p2) {
    return _mod(p1.x * p2.z - p2.x * p1.z) == BigInt.zero &&
        _mod(p1.y * p2.z - p2.y * p1.z) == BigInt.zero;
  }
}

class _ExtPoint {
  final BigInt x;
  final BigInt y;
  final BigInt z;
  final BigInt t;
  const _ExtPoint(this.x, this.y, this.z, this.t);
}
