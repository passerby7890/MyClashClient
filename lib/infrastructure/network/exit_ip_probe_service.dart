// lib/infrastructure/network/exit_ip_probe_service.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../core_daemon/core_daemon.dart';

class ExitIpInfo {
  final String rawIp;
  final String countryCode;

  const ExitIpInfo({
    required this.rawIp,
    required this.countryCode,
  });

  /// 遮蔽末段展示（例如 203.0.113.*** / 2001:db8::***），保護截圖與錄屏隱私
  String get maskedIp {
    final trimmed = rawIp.trim();
    if (trimmed.contains('.')) {
      final parts = trimmed.split('.');
      if (parts.length == 4) {
        return '${parts[0]}.${parts[1]}.${parts[2]}.***';
      }
    }
    if (trimmed.contains(':')) {
      final idx = trimmed.lastIndexOf(':');
      if (idx > 0) {
        return '${trimmed.substring(0, idx)}:***';
      }
    }
    return '***';
  }

  String formatDisplay({bool reveal = false}) {
    final cc = countryCode.trim().toUpperCase();
    final ipPart = reveal ? rawIp : maskedIp;
    return cc.isNotEmpty ? '$cc · $ipPart' : ipPart;
  }
}

/// 隱私優先出口 IP 探測服務 (僅在隧道已連線時透過 127.0.0.1:7890 探測；未連線絕對禁止洩露真實本機公網 IP)
class ExitIpProbeService extends ChangeNotifier {
  ExitIpProbeService._();
  static final ExitIpProbeService instance = ExitIpProbeService._();

  ExitIpInfo? _current;
  ExitIpInfo? get current => _current;

  bool _isProbing = false;
  bool get isProbing => _isProbing;
  int _probeSeq = 0;

  @visibleForTesting
  Future<ExitIpInfo?> Function()? debugProbeOverride;

  void clear() {
    _probeSeq++;
    if (_current != null || _isProbing) {
      _current = null;
      _isProbing = false;
      notifyListeners();
    }
  }

  Future<bool> _waitForProxyReady(int proxyPort, {int timeoutMs = 6000}) async {
    final deadline = DateTime.now().add(Duration(milliseconds: timeoutMs));
    while (DateTime.now().isBefore(deadline)) {
      Socket? sock;
      try {
        sock = await Socket.connect(
          '127.0.0.1',
          proxyPort,
          timeout: const Duration(milliseconds: 250),
        );
        return true;
      } catch (_) {
      } finally {
        sock?.destroy();
      }
      await Future.delayed(const Duration(milliseconds: 180));
    }
    return false;
  }

  Future<ExitIpInfo?> probeIfConnected(
    CoreDaemon coreDaemon, {
    int proxyPort = 7890,
  }) async {
    // 嚴格隱私守則：未處於已連線狀態絕不對外發起任何探測請求
    if (!coreDaemon.state.isConnected) {
      clear();
      return null;
    }

    final seq = ++_probeSeq;
    _isProbing = true;
    notifyListeners();
    try {
      ExitIpInfo? info;
      if (debugProbeOverride != null) {
        info = await debugProbeOverride!();
      } else {
        final ready = await _waitForProxyReady(proxyPort, timeoutMs: 6000);
        if (!ready || seq != _probeSeq || !coreDaemon.state.isConnected) {
          return null;
        }
        info = await _raceEndpointsViaProxy(proxyPort: proxyPort);
        if (info == null && seq == _probeSeq && coreDaemon.state.isConnected) {
          await Future.delayed(const Duration(milliseconds: 650));
          if (seq == _probeSeq && coreDaemon.state.isConnected) {
            info = await _raceEndpointsViaProxy(proxyPort: proxyPort);
          }
        }
      }

      if (seq != _probeSeq || !coreDaemon.state.isConnected) {
        if (!coreDaemon.state.isConnected) {
          clear();
        }
        return null;
      }

      _current = info;
      return info;
    } catch (_) {
      return null;
    } finally {
      if (seq == _probeSeq) {
        _isProbing = false;
        notifyListeners();
      }
    }
  }

  Future<ExitIpInfo?> _raceEndpointsViaProxy({required int proxyPort}) async {
    final endpoints = <String>[
      'https://api.ip.sb/geoip',
      'https://ipwho.is/',
      'https://ifconfig.co/json',
    ];

    final completer = Completer<ExitIpInfo?>();
    int pending = endpoints.length;

    for (final url in endpoints) {
      unawaited(() async {
        ExitIpInfo? parsed;
        HttpClient? client;
        try {
          client = HttpClient()
            ..connectionTimeout = const Duration(milliseconds: 4500)
            ..findProxy = (_) => 'PROXY 127.0.0.1:$proxyPort';
          final req = await client
              .getUrl(Uri.parse(url))
              .timeout(const Duration(milliseconds: 4500));
          req.headers.set('Accept', 'application/json');
          req.headers.set('User-Agent', 'curl/8.5.0');
          final res = await req.close().timeout(const Duration(milliseconds: 4500));
          if (res.statusCode == 200) {
            final body = await res.transform(utf8.decoder).join().timeout(
                  const Duration(milliseconds: 2500),
                );
            final decoded = jsonDecode(body);
            if (decoded is Map) {
              final ip = (decoded['ip'] ?? decoded['query'])?.toString().trim() ?? '';
              final cc = (decoded['country_code'] ??
                      decoded['countryCode'] ??
                      decoded['country_iso'] ??
                      '')
                  .toString()
                  .trim()
                  .toUpperCase();
              if (ip.isNotEmpty) {
                parsed = ExitIpInfo(rawIp: ip, countryCode: cc);
              }
            }
          } else {
            await res.drain();
          }
        } catch (_) {
        } finally {
          client?.close(force: true);
        }

        if (!completer.isCompleted && parsed != null) {
          completer.complete(parsed);
          return;
        }
        pending--;
        if (pending <= 0 && !completer.isCompleted) {
          completer.complete(null);
        }
      }());
    }

    return completer.future.timeout(
      const Duration(milliseconds: 5200),
      onTimeout: () => null,
    );
  }
}
