// test/macos_native_proxy_test.dart

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flclash_v2board_client/infrastructure/core_daemon/macos_native_proxy.dart';
import 'package:flclash_v2board_client/infrastructure/core_daemon/traffic_stats.dart';

void main() {
  group('🍎【macOS 原生代理服務與 Mihomo 內核驅動驗證測試】', () {
    test('1. MacosNativeProxy 單例與預設狀態驗證', () {
      final service = MacosNativeProxy.instance;
      expect(service, isNotNull);
      expect(service.isCoreRunning, isFalse);
      expect(service.isProxyEnabled, isFalse);
      expect(service.secret.isNotEmpty, isTrue);
    });

    test('2. 流量數據模型 (TrafficStats) 解析與 SSE JSON 格式對齊驗證', () {
      const sampleJson = '{"up":1048576,"down":5242880,"upTotal":20971520,"downTotal":104857600}';
      final map = jsonDecode(sampleJson) as Map<String, dynamic>;

      final stats = TrafficStats(
        upSpeed: (map['up'] as num).toInt(),
        downSpeed: (map['down'] as num).toInt(),
        totalUp: (map['upTotal'] as num).toInt(),
        totalDown: (map['downTotal'] as num).toInt(),
      );

      expect(stats.upSpeed, equals(1048576));
      expect(stats.downSpeed, equals(5242880));
      expect(stats.upSpeedFormatted, equals('1.00 MB/s'));
      expect(stats.downSpeedFormatted, equals('5.00 MB/s'));
      expect(stats.totalUpFormatted, equals('20.0 MB'));
      expect(stats.totalDownFormatted, equals('100.0 MB'));
    });

    test('3. 管理員權限模擬與 TUN 模式就緒驗證', () async {
      final service = MacosNativeProxy.instance;

      MacosNativeProxy.mockIsAdmin = true;
      expect(await service.isRunningAsAdmin(), isTrue);

      MacosNativeProxy.mockIsAdmin = false;
      expect(await service.isRunningAsAdmin(), isFalse);

      MacosNativeProxy.mockIsAdmin = null;

      MacosNativeProxy.mockIsWintun = true;
      expect(await service.isWintunAvailable(), isTrue);
      MacosNativeProxy.mockIsWintun = null;
    });

    test('4. 核心二進位路徑定位與安全斷線防網斷機制', () async {
      final service = MacosNativeProxy.instance;
      final path = service.getMihomoExecutablePath();
      expect(path, isNotEmpty);
      expect(path.contains('tianhe_engine') || path.contains('mihomo'), isTrue);

      // 執行 stopCore
      await service.stopCore();
      expect(service.isProxyEnabled, isFalse);
      expect(service.isCoreRunning, isFalse);
    });

    test('5. TN2206 佈局回歸測試：geoDbSourceBases 必須包含 Contents/Resources 且正確同步離線庫', () async {
      final tmp = await Directory.systemTemp.createTemp('tianhe_mac_geodb_test_');
      try {
        final fakeContents = Directory('${tmp.path}/Tianhe.app/Contents');
        final fakeResources = Directory('${fakeContents.path}/Resources');
        final fakeCoreDir = Directory('${tmp.path}/app_support/TianheNetwork/core');
        await fakeResources.create(recursive: true);
        await fakeCoreDir.create(recursive: true);

        // 模擬 v3.5.0/v3.6.0 真實 TN2206 封裝：GeoDB 位於 Contents/Resources/ 根目錄，無 tools/ 子目錄
        final dbPayloads = {
          'Country.mmdb': List<int>.filled(64, 1),
          'GeoSite.dat': List<int>.filled(64, 2),
          'geoip.metadb': List<int>.filled(64, 3),
          'GeoIP.dat': List<int>.filled(64, 4),
          'ASN.mmdb': List<int>.filled(64, 5),
        };
        for (final entry in dbPayloads.entries) {
          await File('${fakeResources.path}/${entry.key}').writeAsBytes(entry.value, flush: true);
        }

        final bases = MacosNativeProxy.geoDbSourceBases(
          contentsDir: fakeContents.path,
          cwd: tmp.path,
          legacy: 'mihomo',
        );
        expect(bases.first, equals(fakeResources.path));

        // 同步前應明確偵測缺失
        expect(MacosNativeProxy.missingRequiredGeoDatabases(fakeCoreDir), isNotEmpty);

        final missing = await MacosNativeProxy.syncGeoDatabases(
          coreDir: fakeCoreDir,
          sourceBases: bases,
        );
        expect(missing, isEmpty);
        expect(MacosNativeProxy.missingRequiredGeoDatabases(fakeCoreDir), isEmpty);

        for (final entry in dbPayloads.entries) {
          final dst = File('${fakeCoreDir.path}/${entry.key}');
          expect(await dst.exists(), isTrue, reason: '${entry.key} 必須被複製到 coreDir');
          expect(await dst.length(), equals(entry.value.length));
        }

        // 模擬 0-byte 損毀檔案，驗證會自動偵測並重拷修復
        final corruptGeoSite = File('${fakeCoreDir.path}/GeoSite.dat');
        await corruptGeoSite.writeAsBytes(const [], flush: true);
        expect(MacosNativeProxy.missingRequiredGeoDatabases(fakeCoreDir), contains('GeoSite.dat'));

        await MacosNativeProxy.syncGeoDatabases(
          coreDir: fakeCoreDir,
          sourceBases: bases,
        );
        expect(await corruptGeoSite.length(), equals(64));
        expect(MacosNativeProxy.missingRequiredGeoDatabases(fakeCoreDir), isEmpty);
      } finally {
        if (await tmp.exists()) {
          await tmp.delete(recursive: true);
        }
      }
    });
  });
}
