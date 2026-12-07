// lib/infrastructure/updater/in_app_updater.dart

import 'dart:async';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../core/constants/app_constants.dart';
import '../../core/i18n/i18n_service.dart';
import '../../core/network/tls_policy.dart';
import '../../core/utils/error_sanitizer.dart';
import '../config/remote_config_model.dart';
import '../core_daemon/core_daemon.dart';
import '../core_daemon/macos_native_proxy.dart';

/// 更新檢查結果模型
class UpdateCheckResult {
  final bool hasUpdate;
  final bool isForceUpdate;
  final String currentVersion;
  final String latestVersion;
  final String? changelog;
  final String? downloadUrl;
  final List<String> mirrorUrls;
  final String? sha256;

  const UpdateCheckResult({
    required this.hasUpdate,
    required this.isForceUpdate,
    required this.currentVersion,
    required this.latestVersion,
    this.changelog,
    this.downloadUrl,
    this.mirrorUrls = const [],
    this.sha256,
  });

  factory UpdateCheckResult.none(String currentVersion) => UpdateCheckResult(
        hasUpdate: false,
        isForceUpdate: false,
        currentVersion: currentVersion,
        latestVersion: currentVersion,
      );
}

/// 應用程式自動更新服務
/// 支援版本比對、完整性雜湊驗證與全平台原位覆蓋安裝
class InAppUpdater {
  final Dio _dio;

  InAppUpdater({Dio? dio}) : _dio = dio ?? _createDirectDio();

  static Dio _createDirectDio() {
    final dio = Dio();
    if (!kIsWeb) {
      dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient();
          client.findProxy = (uri) => 'DIRECT';
          client.badCertificateCallback =
              (cert, host, port) => TlsPolicy.isIpLiteralHost(host);
          return client;
        },
      );
    }
    return dio;
  }

  /// 檢查是否有新版本
  Future<UpdateCheckResult> checkForUpdates({
    required RemoteConfigModel remoteConfig,
    String? mockCurrentVersion,
  }) async {
    String currentVersion = mockCurrentVersion ?? AppConstants.appVersion;

    if (mockCurrentVersion == null) {
      try {
        final packageInfo = await PackageInfo.fromPlatform();
        if (packageInfo.version.isNotEmpty && packageInfo.version != '0.0.0') {
          currentVersion = packageInfo.version;
        }
      } catch (_) {
        currentVersion = AppConstants.appVersion;
      }
    }

    final hasUpdate = remoteConfig.hasNewVersion(currentVersion);
    final isForce = remoteConfig.isForceUpdate(currentVersion);

    if (!hasUpdate) {
      return UpdateCheckResult.none(currentVersion);
    }

    String? downloadUrl;
    String? fileSha256;
    List<String> mirrors = const [];
    if (kIsWeb) {
      downloadUrl = remoteConfig.dmgUrl ?? remoteConfig.apkUrl;
      mirrors = remoteConfig.allDmgUrls.isNotEmpty ? remoteConfig.allDmgUrls : remoteConfig.allApkUrls;
      fileSha256 = remoteConfig.dmgSha256 ?? remoteConfig.apkSha256;
    } else if (Platform.isMacOS) {
      mirrors = remoteConfig.allDmgUrls;
      downloadUrl = mirrors.isNotEmpty ? mirrors.first : (remoteConfig.dmgUrl ?? remoteConfig.exeUrl);
      fileSha256 = remoteConfig.dmgSha256 ?? remoteConfig.exeSha256;
    } else if (Platform.isAndroid) {
      mirrors = remoteConfig.allApkUrls;
      downloadUrl = remoteConfig.apkUrl;
      fileSha256 = remoteConfig.apkSha256;
    } else {
      mirrors = remoteConfig.allDmgUrls;
      downloadUrl = remoteConfig.dmgUrl ?? remoteConfig.apkUrl ?? remoteConfig.exeUrl;
      fileSha256 = remoteConfig.dmgSha256 ?? remoteConfig.apkSha256 ?? remoteConfig.exeSha256;
    }

    return UpdateCheckResult(
      hasUpdate: true,
      isForceUpdate: isForce,
      currentVersion: currentVersion,
      latestVersion: remoteConfig.latestVersion,
      changelog: remoteConfig.changelog,
      downloadUrl: downloadUrl,
      mirrorUrls: mirrors,
      sha256: fileSha256,
    );
  }

  /// 從雲端更新清單端點獲取最新更新資訊
  Future<UpdateCheckResult> checkOssJsonUpdates({
    String? mockCurrentVersion,
    String? customUrl,
  }) async {
    String currentVersion = mockCurrentVersion ?? AppConstants.appVersion;
    if (mockCurrentVersion == null) {
      try {
        final packageInfo = await PackageInfo.fromPlatform();
        if (packageInfo.version.isNotEmpty && packageInfo.version != '0.0.0') {
          currentVersion = packageInfo.version;
        }
      } catch (_) {
        currentVersion = AppConstants.appVersion;
      }
    }

    final url = customUrl ?? AppConstants.ossUpdateJsonUrl;
    try {
      final response = await _dio.get(url, options: Options(responseType: ResponseType.json));
      final data = response.data;
      if (data is Map) {
        final latestVersion = (data['version'] ?? AppConstants.appVersion).toString();
        final body = (data['body'] ?? '').toString();
        String? downloadUrl;
        String? sha256Val;

        if (data['platforms'] is Map) {
          final platforms = data['platforms'] as Map;
          if (Platform.isMacOS && platforms['macos'] is Map) {
            downloadUrl = platforms['macos']['download_url']?.toString();
            sha256Val = (platforms['macos']['sha256'] ?? platforms['macos']['file_sha256'])?.toString();
          } else if (Platform.isAndroid && platforms['android'] is Map) {
            downloadUrl = platforms['android']['download_url']?.toString();
            sha256Val = (platforms['android']['sha256'] ?? platforms['android']['file_sha256'])?.toString();
          }
        }
        downloadUrl ??= data['download_url']?.toString();
        sha256Val ??= (data['sha256'] ?? data['file_sha256'])?.toString();

        final hasUpdate = isNewerVersion(currentVersion, latestVersion);
        return UpdateCheckResult(
          hasUpdate: hasUpdate,
          isForceUpdate: false,
          currentVersion: currentVersion,
          latestVersion: latestVersion,
          changelog: body,
          downloadUrl: downloadUrl,
          sha256: sha256Val,
        );
      }
    } catch (_) {
      SafeLog.d('[InAppUpdater] 檢查遠端更新清單未命中，維持當前版本狀態');
    }

    return UpdateCheckResult.none(currentVersion);
  }

  /// 比較版本號: 若 remote > current 則返回 true
  static bool isNewerVersion(String currentVersion, String remoteVersion) {
    try {
      final cParts = currentVersion.split('.').map((e) => int.tryParse(e) ?? 0).toList();
      final rParts = remoteVersion.split('.').map((e) => int.tryParse(e) ?? 0).toList();
      while (cParts.length < 3) {
        cParts.add(0);
      }
      while (rParts.length < 3) {
        rParts.add(0);
      }

      for (int i = 0; i < 3; i++) {
        if (rParts[i] > cParts[i]) return true;
        if (rParts[i] < cParts[i]) return false;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  static const int minSpeedBytesPerSec = 81920; // 80 KB/s
  static const Duration slowSpeedWindow = Duration(seconds: 5);

  /// 下載並執行安裝 (支援 .part HTTP Range 斷點續傳、5 秒慢速自動切鏡像與 7890 本地代理兜底)
  /// [onProgress] 回報下載進度 (0.0 ~ 1.0)
  /// [expectedSha256] 若提供則在喚醒安裝器前嚴格驗證 SHA-256 雜湊
  Future<void> downloadAndInstall({
    required String downloadUrl,
    List<String>? mirrorUrls,
    String? expectedSha256,
    required void Function(double progress, String statusText) onProgress,
  }) async {
    final candidates = <String>{
      if (downloadUrl.trim().isNotEmpty) downloadUrl.trim(),
      ...?mirrorUrls?.map((u) => u.trim()).where((u) => u.isNotEmpty),
    }.toList();
    if (candidates.isEmpty) {
      throw ArgumentError('更新套件位址無效');
    }

    // Web / iOS 等平台調起系統瀏覽器跳轉
    if (kIsWeb || (!Platform.isAndroid && !Platform.isMacOS)) {
      final uri = Uri.parse(candidates.first);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
      return;
    }

    final savePath = await _resolveWritableSavePath();

    // 1. 下載安裝檔案 (斷點續傳 + 鏡像競備 + 本地代理兜底 + SHA-256)
    try {
      await downloadWithRangeResumeAndFailover(
        candidates: candidates,
        savePath: savePath,
        expectedSha256: expectedSha256,
        onProgress: onProgress,
      );
    } catch (e) {
      throw Exception(ErrorSanitizer.sanitize(e));
    }

    onProgress(1.0, '下載完成，正在啟動安裝程式...');

    // 2. 喚醒各平台系統安裝器
    if (Platform.isAndroid) {
      final result = await OpenFilex.open(savePath);
      if (result.type != ResultType.done) {
        throw Exception('喚醒安裝程式失敗，請確認已開啟安裝權限');
      }
    } else if (Platform.isMacOS) {
      try {
        await CoreDaemon.instance.stop();
        await MacosNativeProxy.instance.stopCore();
      } catch (_) {}
      await _installMacDmgAtomically(savePath);
    }
  }

  Future<bool> _canReachLocalProxy7890() async {
    Socket? sock;
    try {
      sock = await Socket.connect('127.0.0.1', 7890, timeout: const Duration(milliseconds: 250));
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        sock?.destroy();
      } catch (_) {}
    }
  }

  Future<void> _consumeStreamWithSpeedGuard({
    required HttpClientResponse stream,
    required IOSink sink,
    required int initialOffset,
    required int totalBytes,
    required Duration slowWindow,
    required int minBytesPerSec,
    required void Function(double progress, String statusText) onProgress,
  }) async {
    int downloaded = initialOffset;
    var windowStart = DateTime.now();
    int windowBytes = 0;

    await for (final chunk in stream.timeout(const Duration(seconds: 12))) {
      sink.add(chunk);
      downloaded += chunk.length;
      windowBytes += chunk.length;

      if (totalBytes > 0) {
        final progress = (downloaded / totalBytes).clamp(0.0, 0.98);
        final percent = (progress * 100).toInt();
        onProgress(progress, '正在下載更新套件... $percent%');
      } else {
        onProgress(0.5, '正在下載更新中...');
      }

      final elapsedMs = DateTime.now().difference(windowStart).inMilliseconds;
      if (elapsedMs >= slowWindow.inMilliseconds) {
        final bytesPerSec = (windowBytes * 1000) ~/ elapsedMs;
        if (bytesPerSec < minBytesPerSec) {
          throw _SlowMirrorException(bytesPerSec);
        }
        windowStart = DateTime.now();
        windowBytes = 0;
      }
    }
  }

  /// 支援 .part 斷點續傳、5 秒 < 80 KB/s 自動切換鏡像與 127.0.0.1:7890 代理兜底之更新下載引擎
  Future<void> downloadWithRangeResumeAndFailover({
    required List<String> candidates,
    required String savePath,
    String? expectedSha256,
    required void Function(double progress, String statusText) onProgress,
    Duration slowWindow = slowSpeedWindow,
    int minBytesPerSec = minSpeedBytesPerSec,
  }) async {
    final partPath = '$savePath.part';
    final partFile = File(partPath);
    if (!await partFile.parent.exists()) {
      await partFile.parent.create(recursive: true);
    }

    Future<bool> tryCandidates(bool useLocalProxy) async {
      for (int i = 0; i < candidates.length; i++) {
        final url = candidates[i];
        int existingBytes = await partFile.exists() ? await partFile.length() : 0;
        HttpClient? client;
        IOSink? sink;
        try {
          client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
          client.badCertificateCallback =
              (cert, host, port) => TlsPolicy.isIpLiteralHost(host);
          client.findProxy = (uri) => useLocalProxy ? 'PROXY 127.0.0.1:7890' : 'DIRECT';

          final req = await client.getUrl(Uri.parse(url));
          if (existingBytes > 0) {
            req.headers.set('Range', 'bytes=$existingBytes-');
          }
          final res = await req.close().timeout(const Duration(seconds: 15));

          if (res.statusCode == 416) {
            await res.drain();
            if (await partFile.exists()) {
              await partFile.delete();
            }
            final freshReq = await client.getUrl(Uri.parse(url));
            final freshRes = await freshReq.close().timeout(const Duration(seconds: 15));
            if (freshRes.statusCode < 200 || freshRes.statusCode >= 300) {
              await freshRes.drain();
              continue;
            }
            final totalFresh = freshRes.contentLength > 0 ? freshRes.contentLength : -1;
            sink = partFile.openWrite(mode: FileMode.write);
            await _consumeStreamWithSpeedGuard(
              stream: freshRes,
              sink: sink,
              initialOffset: 0,
              totalBytes: totalFresh,
              slowWindow: slowWindow,
              minBytesPerSec: minBytesPerSec,
              onProgress: onProgress,
            );
            return true;
          }

          if (res.statusCode != 200 && res.statusCode != 206) {
            await res.drain();
            continue;
          }

          final bool isPartial = res.statusCode == 206 && existingBytes > 0;
          if (!isPartial) {
            existingBytes = 0;
          }

          int totalBytes = -1;
          if (isPartial) {
            final cr = res.headers.value('content-range');
            final match = cr != null ? RegExp(r'/(\d+)').firstMatch(cr) : null;
            if (match != null) {
              totalBytes = int.tryParse(match.group(1)!) ?? -1;
            }
          }
          if (totalBytes <= 0 && res.contentLength > 0) {
            totalBytes = existingBytes + res.contentLength;
          }

          sink = partFile.openWrite(mode: isPartial ? FileMode.append : FileMode.write);
          await _consumeStreamWithSpeedGuard(
            stream: res,
            sink: sink,
            initialOffset: existingBytes,
            totalBytes: totalBytes,
            slowWindow: slowWindow,
            minBytesPerSec: minBytesPerSec,
            onProgress: onProgress,
          );
          return true;
        } on _SlowMirrorException {
          if (i + 1 < candidates.length) {
            onProgress(0.5, I18nService.instance.t('update_switching_mirror'));
          }
        } catch (_) {
          if (i + 1 < candidates.length) {
            onProgress(0.5, I18nService.instance.t('update_switching_mirror'));
          }
        } finally {
          try {
            await sink?.flush();
            await sink?.close();
          } catch (_) {}
          client?.close(force: true);
        }
      }
      return false;
    }

    bool ok = await tryCandidates(false);
    if (!ok) {
      final hasLocalProxy =
          CoreDaemon.instance.state.isConnected || await _canReachLocalProxy7890();
      if (hasLocalProxy) {
        onProgress(0.05, I18nService.instance.t('update_using_proxy_fallback'));
        ok = await tryCandidates(true);
      }
    }

    if (!ok || !await partFile.exists()) {
      throw Exception('更新套件下載失敗，所有鏡像與加速通道均無法完成下載');
    }

    if (expectedSha256 != null && expectedSha256.trim().isNotEmpty) {
      onProgress(0.99, '正在驗證安裝包完整性...');
      final fileBytes = await partFile.readAsBytes();
      final actualHash = sha256.convert(fileBytes).toString().toLowerCase();
      if (actualHash != expectedSha256.trim().toLowerCase()) {
        try {
          await partFile.delete();
        } catch (_) {}
        throw Exception('更新安裝包完整性校驗未通過，安裝已安全阻斷');
      }
    }

    final destFile = File(savePath);
    if (await destFile.exists()) {
      await destFile.delete();
    }
    await partFile.rename(savePath);
  }

  /// 偵測是否正處於 macOS Gatekeeper AppTranslocation 唯讀隨機沙盒路徑
  static bool isAppTranslocated([String? executablePath]) {
    final p = executablePath ?? Platform.resolvedExecutable;
    return p.contains('/AppTranslocation/');
  }

  Future<String> _resolveWritableSavePath() async {
    final fileName = Platform.isAndroid
        ? 'update_release.apk'
        : (Platform.isMacOS ? 'update_release.dmg' : 'update_setup.exe');
    if (!kIsWeb && Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        final cacheDir = Directory('$home/Library/Caches/TianheNetwork/updates');
        try {
          if (!await cacheDir.exists()) {
            await cacheDir.create(recursive: true);
          }
          return '${cacheDir.path}/$fileName';
        } catch (_) {}
      }
    }
    final tempDir = await getTemporaryDirectory();
    return '${tempDir.path}/$fileName';
  }

  Future<void> _installMacDmgAtomically(String dmgPath) async {
    try {
      await Process.run('xattr', ['-dr', 'com.apple.quarantine', dmgPath]);
    } catch (_) {}

    if (isAppTranslocated()) {
      SafeLog.d('[InAppUpdater] 偵測到 AppTranslocation 沙盒，引導以標準 DMG 拖曳安裝並去除隔離屬性');
      await Process.start('open', [dmgPath], mode: ProcessStartMode.detached);
      return;
    }

    final mountPoint = Directory('${Directory.systemTemp.path}/tianhe_dmg_mnt_${DateTime.now().millisecondsSinceEpoch}');
    bool mounted = false;
    try {
      await mountPoint.create(recursive: true);
      final attachRes = await Process.run('hdiutil', [
        'attach',
        '-nobrowse',
        '-quiet',
        '-mountpoint',
        mountPoint.path,
        dmgPath,
      ]);
      if (attachRes.exitCode != 0) {
        await Process.start('open', [dmgPath], mode: ProcessStartMode.detached);
        return;
      }
      mounted = true;

      Directory? foundApp;
      for (final entity in mountPoint.listSync()) {
        if (entity is Directory && entity.path.toLowerCase().endsWith('.app')) {
          foundApp = entity;
          break;
        }
      }
      if (foundApp == null) {
        await Process.start('open', [dmgPath], mode: ProcessStartMode.detached);
        return;
      }

      const targetApp = '/Applications/Tianhe.app';
      const backupApp = '/Applications/Tianhe.app.bak';
      final targetDir = Directory(targetApp);
      final backupDir = Directory(backupApp);

      try {
        if (await backupDir.exists()) {
          await backupDir.delete(recursive: true);
        }
        if (await targetDir.exists()) {
          await targetDir.rename(backupApp);
        }
        final copyRes = await Process.run('ditto', [foundApp.path, targetApp]);
        if (copyRes.exitCode != 0) {
          throw ProcessException('ditto', [foundApp.path, targetApp], copyRes.stderr.toString(), copyRes.exitCode);
        }
        await Process.run('xattr', ['-dr', 'com.apple.quarantine', targetApp]);
        if (await backupDir.exists()) {
          await backupDir.delete(recursive: true);
        }
        await Process.start('open', ['-n', targetApp], mode: ProcessStartMode.detached);
        exit(0);
      } catch (_) {
        if (!await targetDir.exists() && await backupDir.exists()) {
          try {
            await backupDir.rename(targetApp);
          } catch (_) {}
        }
        await Process.start('open', [dmgPath], mode: ProcessStartMode.detached);
      }
    } finally {
      if (mounted) {
        try {
          await Process.run('hdiutil', ['detach', mountPoint.path, '-quiet']);
        } catch (_) {}
      }
      try {
        if (await mountPoint.exists()) {
          await mountPoint.delete(recursive: true);
        }
      } catch (_) {}
    }
  }
}

class _SlowMirrorException implements Exception {
  final int bytesPerSec;
  _SlowMirrorException(this.bytesPerSec);
}

