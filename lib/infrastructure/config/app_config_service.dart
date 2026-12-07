// lib/infrastructure/config/app_config_service.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/constants/app_constants.dart';
import '../../core/crypto/aes_decryptor.dart';
import '../../core/crypto/config_signature_verifier.dart';
import '../../core/network/tls_policy.dart';
import '../../core/rust/tianhe_rust_bridge.dart';
import '../../core/utils/error_sanitizer.dart';
import 'doh_resolver.dart';
import 'remote_config_model.dart';

/// 全域動態配置服務 (v3.5.0)
/// 嚴格強制 Ed25519 驗簽與單調遞增 config_rev 防回滾保護
class AppConfigService {
  final DohResolver _dohResolver;
  final AesDecryptor _aesDecryptor;
  final http.Client? _injectedHttpClient;
  final bool _hasCustomDependencies;
  SharedPreferences? _prefs;

  RemoteConfigModel? _activeConfig;
  int _activeDomainIndex = 0;
  List<String> _racedApiDomains = [];
  final Map<String, int> _apiLatencies = {};
  int _lastSeenConfigRev = 0;

  static const int clockSkewThresholdSeconds = 120;
  final ValueNotifier<int?> clockSkewNotifier = ValueNotifier<int?>(null);
  bool _clockSkewDismissed = false;
  int? _lastClockSkewSeconds;

  int? get lastClockSkewSeconds => _lastClockSkewSeconds;
  bool get isClockSkewDetected =>
      !_clockSkewDismissed &&
      _lastClockSkewSeconds != null &&
      _lastClockSkewSeconds!.abs() > clockSkewThresholdSeconds;

  void dismissClockSkewWarning() {
    _clockSkewDismissed = true;
    clockSkewNotifier.value = null;
  }

  /// 檢查伺服器 HTTP Date 標頭與本機 UTC 時鐘偏差 (> 120 秒觸發提醒，避免 TLS/TOTP/簽章異常)
  void recordServerDateHeader(String? dateHeader, {DateTime? localNowOverride}) {
    if (dateHeader == null || dateHeader.trim().isEmpty) return;
    try {
      final serverUtc = HttpDate.parse(dateHeader.trim()).toUtc();
      final localUtc = (localNowOverride ?? DateTime.now()).toUtc();
      final diffSec = serverUtc.difference(localUtc).inSeconds;
      _lastClockSkewSeconds = diffSec;
      if (diffSec.abs() > clockSkewThresholdSeconds) {
        if (!_clockSkewDismissed) {
          clockSkewNotifier.value = diffSec;
        }
      } else {
        _clockSkewDismissed = false;
        clockSkewNotifier.value = null;
      }
    } catch (_) {}
  }

  AppConfigService({
    DohResolver? dohResolver,
    AesDecryptor? aesDecryptor,
    SharedPreferences? prefs,
    http.Client? httpClient,
  })  : _hasCustomDependencies =
            dohResolver != null || aesDecryptor != null || httpClient != null,
        _dohResolver = dohResolver ?? DohResolver(),
        _aesDecryptor = aesDecryptor ?? AesDecryptor(),
        _prefs = prefs,
        _injectedHttpClient = httpClient {
    _loadLastSeenConfigRev();
  }

  int get lastSeenConfigRev => _lastSeenConfigRev;
  int get effectiveMinConfigRev =>
      math.max(AppConstants.minConfigRev, _lastSeenConfigRev);

  void _loadLastSeenConfigRev() {
    try {
      final stored = _prefs?.getInt(AppConstants.storageLastSeenConfigRev) ?? 0;
      if (stored > _lastSeenConfigRev) {
        _lastSeenConfigRev = stored;
      }
    } catch (_) {}
  }

  Future<void> _saveVerifiedRev(int rev) async {
    if (rev <= _lastSeenConfigRev) return;
    _lastSeenConfigRev = rev;
    try {
      await _prefs?.setInt(AppConstants.storageLastSeenConfigRev, rev);
    } catch (_) {
      SafeLog.d('[AppConfigService] config_rev 水位持久化略過');
    }
  }

  /// 嚴格檢驗遠端配置之 Ed25519 簽章與單調遞增 config_rev 水位
  /// 任何未簽章、未知 kid、遭竄改或版本回滾降級一律拋出 FormatException
  RemoteConfigModel verifyAndParseRemoteConfig(
    Map<String, dynamic> map, {
    int? minConfigRevOverride,
  }) {
    final floor = minConfigRevOverride ?? effectiveMinConfigRev;
    ConfigSignatureVerifier.verifyConfigMap(map, minConfigRev: floor);
    return RemoteConfigModel.fromJson(map);
  }

  /// 當前使用的遠端配置
  RemoteConfigModel get activeConfig {
    if (_activeConfig != null) return _activeConfig!;
    return RemoteConfigModel.fallback(
      fallbackDomains: AppConstants.fallbackApiDomains,
    );
  }

  /// 取得所有經客戶端競速排序後的 API 候選網域清單
  List<String> get availableApiDomains =>
      _racedApiDomains.isNotEmpty ? _racedApiDomains : activeConfig.allApiDomains;

  /// 當前活躍的 API 網域 (取自競速最佳或備災輪替端點)
  String get currentApiDomain {
    final domains = availableApiDomains;
    if (domains.isEmpty) {
      return AppConstants.fallbackApiDomains.first;
    }
    if (_activeDomainIndex >= domains.length) {
      _activeDomainIndex = 0;
    }
    return domains[_activeDomainIndex];
  }

  /// 各端點實測延遲記錄 (ms)
  Map<String, int> get apiLatencies => Map.unmodifiable(_apiLatencies);

  /// 取得動態配置中的緊急破盾前置代理節點 (可選)
  dynamic get bootstrapProxy => activeConfig.bootstrapProxy;

  /// 對所有候選 API 端點並行競速 (Racing Benchmark)，以客戶端實測延遲建立最優與備災救援排序
  Future<void> raceApiHosts() async {
    final candidates = activeConfig.allApiDomains;
    if (candidates.length <= 1) {
      _racedApiDomains = List.from(candidates);
      return;
    }

    final results = <String, int>{};
    final client = createDirectClient();

    try {
      final futures = candidates.map((domain) async {
        final stopwatch = Stopwatch()..start();
        try {
          var cleanDomain = domain.trim();
          while (cleanDomain.endsWith('/')) {
            cleanDomain = cleanDomain.substring(0, cleanDomain.length - 1);
          }
          final uri = Uri.parse('$cleanDomain/api/v1/guest/comm/config');
          final resp =
              await client.get(uri).timeout(const Duration(milliseconds: 2500));
          stopwatch.stop();
          if (resp.statusCode == 200 ||
              resp.statusCode == 422 ||
              resp.statusCode == 404) {
            results[domain] = stopwatch.elapsedMilliseconds;
          }
        } catch (_) {
          // 網路不可達或超時，不納入即時優先級
        }
      });

      await Future.wait(futures);
    } finally {
      client.close();
    }

    if (results.isNotEmpty) {
      final sorted = results.keys.toList()
        ..sort((a, b) => (results[a] ?? 9999).compareTo(results[b] ?? 9999));
      for (final c in candidates) {
        if (!sorted.contains(c)) {
          sorted.add(c);
        }
      }
      _racedApiDomains = sorted;
      _apiLatencies.addAll(results);
      _activeDomainIndex = 0;
      SafeLog.d(
          '[AppConfigService] 線路競速完成，最優延遲: ${results[_racedApiDomains.first]}ms，可用備援數: ${_racedApiDomains.length}');
    } else {
      _racedApiDomains = List.from(candidates);
    }
  }

  /// 備災救援模式：當前 API 不穩或斷線時，自動切換至下一個備援 API 網域
  String switchNextApiDomain() {
    final domains = availableApiDomains;
    if (domains.length <= 1) return currentApiDomain;
    _activeDomainIndex = (_activeDomainIndex + 1) % domains.length;
    final next = currentApiDomain;
    SafeLog.d('[AppConfigService] 備災救援模式啟動，已切換至備援線路 #$_activeDomainIndex');
    return next;
  }

  /// 將指定的主機正式扶正為全域 currentApiDomain (放置於最優先第 0 順位)
  void setCurrentApiDomain(String domain) {
    var cleanDomain = domain.trim();
    while (cleanDomain.endsWith('/')) {
      cleanDomain = cleanDomain.substring(0, cleanDomain.length - 1);
    }
    if (cleanDomain.endsWith('/api/v1')) {
      cleanDomain = cleanDomain.substring(0, cleanDomain.length - 7);
    }
    if (cleanDomain.isEmpty) return;

    if (_racedApiDomains.isEmpty) {
      _racedApiDomains = List.from(activeConfig.allApiDomains);
    }
    _racedApiDomains.remove(cleanDomain);
    _racedApiDomains.insert(0, cleanDomain);
    _activeDomainIndex = 0;
    SafeLog.d('[AppConfigService] 已扶正最快通訊線路為首選 (候選總數: ${_racedApiDomains.length})');
  }

  /// 動態添加備用主機至候選池末尾 (去絕對網址化備援機制)
  void addCandidateDomain(String domain) {
    var cleanDomain = domain.trim();
    while (cleanDomain.endsWith('/')) {
      cleanDomain = cleanDomain.substring(0, cleanDomain.length - 1);
    }
    if (cleanDomain.endsWith('/api/v1')) {
      cleanDomain = cleanDomain.substring(0, cleanDomain.length - 7);
    }
    if (cleanDomain.isEmpty) return;

    if (_racedApiDomains.isEmpty) {
      _racedApiDomains = List.from(activeConfig.allApiDomains);
    }
    if (!_racedApiDomains.contains(cleanDomain)) {
      _racedApiDomains.add(cleanDomain);
      SafeLog.d('[AppConfigService] 已新增額外備援線路至候選池 (候選總數: ${_racedApiDomains.length})');
    }
  }

  /// 初始化服務 (雙軌競速 + Ed25519 強制驗簽 + 單調遞增版號保護 + 400ms 最大 config_rev 決選)
  Future<RemoteConfigModel> initialize() async {
    _prefs ??= await SharedPreferences.getInstance();
    _loadLastSeenConfigRev();
    _loadFromCache();

    // 0. 雙軌優先路徑：委任 Rust 原生引擎並行執行純 IP Wire DoH + 加密端點解密與 ring Ed25519 驗簽
    if (!_hasCustomDependencies &&
        !kIsWeb &&
        Platform.environment['FLUTTER_TEST'] != 'true' &&
        TianheRustBridge.instance.init()) {
      try {
        final rustMap = await TianheRustBridge.instance.resolveRemoteConfig(
          minConfigRev: effectiveMinConfigRev,
        );
        if (rustMap != null) {
          var rustConfig = verifyAndParseRemoteConfig(rustMap);
          await _saveVerifiedRev(rustConfig.configRev);
          rustConfig = await _tryMergeSignedManifest(rustConfig);
          _activeConfig = rustConfig;
          await _saveToCache(rustConfig);
          try {
            await raceApiHosts();
          } catch (_) {}
          return rustConfig;
        }
      } catch (_) {
        SafeLog.d('[AppConfigService] Rust 配置競速未命中，平滑切換至 Dart 已驗簽回退軌道');
      }
    }

    // 1. Dart 回退軌道：並行查詢雲端靜態密文端點 + 多條組態網域，於 400ms 視窗擇高 config_rev 勝出
    try {
      var bestConfig = await _raceHighestRevConfig([
        () => fetchOssConfig(),
        ...AppConstants.configDomains
            .map((domain) => () => fetchRemoteConfigForDomain(domain)),
      ]);
      await _saveVerifiedRev(bestConfig.configRev);
      bestConfig = await _tryMergeSignedManifest(bestConfig);
      _activeConfig = bestConfig;
      await _saveToCache(bestConfig);
      try {
        await raceApiHosts();
      } catch (_) {}
      return bestConfig;
    } catch (_) {
      SafeLog.d('[AppConfigService] 線上配置並行獲取未命中，降級讀取加密快取或兜底配置');
    }

    // 2. 次選：若本地已有快取則使用快取
    if (_activeConfig != null) {
      try {
        await raceApiHosts();
      } catch (_) {}
      return _activeConfig!;
    }

    // 3. 兜底：使用多節點 IP+網域備援陣列
    final directConfig = RemoteConfigModel.fallback(
      fallbackDomains: AppConstants.fallbackApiDomains,
    );
    _activeConfig = directConfig;
    await _saveToCache(directConfig);
    try {
      await raceApiHosts();
    } catch (_) {}
    return directConfig;
  }

  /// 多任務並行競速並開啟 400ms 採樣視窗，在所有有效且通過驗簽的回應中選取最高 config_rev
  Future<RemoteConfigModel> _raceHighestRevConfig(
    List<Future<RemoteConfigModel> Function()> taskFactories, {
    Duration collectWindow = const Duration(milliseconds: 400),
  }) {
    final completer = Completer<RemoteConfigModel>();
    final accepted = <RemoteConfigModel>[];
    int pending = taskFactories.length;
    Timer? windowTimer;

    if (pending == 0) {
      completer.completeError(Exception('動態線路配置來源清單為空'));
      return completer.future;
    }

    void completeWithBest() {
      windowTimer?.cancel();
      if (completer.isCompleted) return;
      if (accepted.isNotEmpty) {
        accepted.sort((a, b) => b.configRev.compareTo(a.configRev));
        completer.complete(accepted.first);
      } else {
        completer.completeError(Exception('動態線路配置獲取失敗'));
      }
    }

    for (final factory in taskFactories) {
      Future<RemoteConfigModel>.sync(factory).then((result) {
        accepted.add(result);
        windowTimer ??= Timer(collectWindow, completeWithBest);
      }).catchError((_) {
        // 單一通道失敗或驗簽拒絕完全隔離
      }).whenComplete(() {
        pending--;
        if (pending == 0) {
          completeWithBest();
        }
      });
    }

    return completer.future;
  }

  /// 建立強制 DIRECT 直連且僅對純 IP 端點放行自簽憑證的 HTTP Client (網域端點嚴格強制 CA 校驗)
  static http.Client createDirectClient() {
    if (kIsWeb) return http.Client();
    return IOClient(TlsPolicy.createApiDirectClient());
  }

  static http.Client _createVerifiedHttpClient() {
    if (kIsWeb) return http.Client();
    return IOClient(TlsPolicy.createVerifiedDirectClient());
  }

  String _sanitizePayloadText(String raw) => raw
      .replaceAll('"', '')
      .replaceAll("'", '')
      .replaceAll(' ', '')
      .replaceAll('\n', '')
      .replaceAll('\r', '')
      .trim();

  RemoteConfigModel _decryptAndVerifyRemoteCiphertext(String rawCiphertext) {
    final sanitized = _sanitizePayloadText(rawCiphertext);
    if (sanitized.isEmpty) {
      throw const FormatException('遠端加密配置內容為空');
    }
    // 嚴格關閉無解密 Base64 JSON 回退漏洞：僅允許 AES-256-CBC 解密後通過 Ed25519 驗簽
    final decryptedJsonStr = _aesDecryptor.decrypt(sanitized);
    final decoded = json.decode(decryptedJsonStr);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('遠端配置 JSON 結構無效');
    }
    return verifyAndParseRemoteConfig(decoded);
  }

  /// 從加密物件儲存獲取並嚴格解密 + Ed25519 驗簽動態配置
  Future<RemoteConfigModel> fetchOssConfig() async {
    final ownClient = _injectedHttpClient == null;
    final client = _injectedHttpClient ?? _createVerifiedHttpClient();
    try {
      final response = await client
          .get(Uri.parse(AppConstants.aliyunOssConfigUrl))
          .timeout(const Duration(milliseconds: 3000));
      if (response.statusCode == 200 && response.body.isNotEmpty) {
        final model = _decryptAndVerifyRemoteCiphertext(response.body);
        await _saveVerifiedRev(model.configRev);
        return model;
      }
      throw Exception('遠端配置端點回應狀態碼非 200: ${response.statusCode}');
    } finally {
      if (ownClient) {
        client.close();
      }
    }
  }

  /// 透過 DoH 解析指定網域並嚴格 AES 解密 + Ed25519 驗簽
  Future<RemoteConfigModel> fetchRemoteConfigForDomain(String domain) async {
    final records = await _dohResolver.resolveTxtRecordsMultiLevel(domain);
    FormatException? lastErr;

    for (final rawTxt in records) {
      if (rawTxt.trim().toLowerCase().startsWith('v=spf')) {
        continue;
      }
      try {
        final model = _decryptAndVerifyRemoteCiphertext(rawTxt);
        await _saveVerifiedRev(model.configRev);
        return model;
      } on FormatException catch (e) {
        lastErr = e;
      } catch (e) {
        lastErr = FormatException('無法解析遠端配置記錄: $e');
      }
    }

    throw lastErr ?? const FormatException('DoH TXT 記錄未包含有效簽章配置');
  }

  /// 透過 DoH 依序容災解析所有候選設定網域並嚴格 AES 解密 + Ed25519 驗簽
  Future<RemoteConfigModel> fetchRemoteConfig() async {
    Object? lastErr;
    for (final domain in AppConstants.configDomains) {
      try {
        return await fetchRemoteConfigForDomain(domain);
      } catch (e) {
        lastErr = e;
      }
    }
    if (lastErr is FormatException) {
      throw lastErr;
    }
    throw FormatException('無法解析遠端配置記錄: $lastErr');
  }

  /// 下載並驗證已簽章的擴充資源 Manifest JSON (含 mirrors、*_sha256 與完整更新日誌)
  Future<RemoteConfigModel?> fetchSignedManifest(String manifestUrl) async {
    final target = manifestUrl.trim();
    if (target.isEmpty) return null;

    final ownClient = _injectedHttpClient == null;
    final client = _injectedHttpClient ?? _createVerifiedHttpClient();
    try {
      final resp = await client
          .get(Uri.parse(target))
          .timeout(const Duration(milliseconds: 3000));
      if (resp.statusCode != 200 || resp.body.trim().isEmpty) {
        return null;
      }
      final trimmed = resp.body.trim();
      Map<String, dynamic> map;
      if (trimmed.startsWith('{')) {
        final decoded = json.decode(trimmed);
        if (decoded is! Map<String, dynamic>) return null;
        map = decoded;
      } else {
        final decrypted = _aesDecryptor.decrypt(_sanitizePayloadText(trimmed));
        final decoded = json.decode(decrypted);
        if (decoded is! Map<String, dynamic>) return null;
        map = decoded;
      }
      ConfigSignatureVerifier.verifyConfigMap(
        map,
        minConfigRev: effectiveMinConfigRev,
      );
      return RemoteConfigModel.fromJson(map);
    } catch (_) {
      return null;
    } finally {
      if (ownClient) {
        client.close();
      }
    }
  }

  Future<RemoteConfigModel> _tryMergeSignedManifest(RemoteConfigModel base) async {
    if (_injectedHttpClient == null &&
        (_hasCustomDependencies ||
            (!kIsWeb && Platform.environment['FLUTTER_TEST'] == 'true'))) {
      return base;
    }
    final candidates = <String>[
      if (base.manifestUrl != null && base.manifestUrl!.trim().isNotEmpty)
        base.manifestUrl!.trim(),
      AppConstants.r2ManifestUrl,
      AppConstants.ossUpdateJsonUrl,
    ];
    for (final url in candidates.toSet()) {
      final manifest = await fetchSignedManifest(url);
      if (manifest != null) {
        return base.mergeSignedManifest(manifest);
      }
    }
    return base;
  }

  /// 從 SharedPreferences 載入快取 (僅允許本地舊版明文快取一次性升級加密)
  void _loadFromCache() {
    final cachedStr = _prefs?.getString(AppConstants.storageCachedConfig);
    if (cachedStr != null && cachedStr.isNotEmpty) {
      try {
        final trimmed = cachedStr.trim();
        if (trimmed.startsWith('{')) {
          final model = RemoteConfigModel.fromRawJson(trimmed);
          _activeConfig = model;
          unawaited(_saveToCache(model));
        } else {
          final decryptedJson = _aesDecryptor.decrypt(trimmed);
          _activeConfig = RemoteConfigModel.fromRawJson(decryptedJson);
        }
      } catch (_) {
        SafeLog.d('[AppConfigService] 本地加密快取校驗未通過，已忽略');
      }
    }
  }

  /// 寫入快取 (強制使用 AES-256-CBC 加密落盤，杜絕本地明文暴露 API IP)
  Future<void> _saveToCache(RemoteConfigModel config) async {
    try {
      final cipherText = _aesDecryptor.encrypt(config.toRawJson());
      await _prefs?.setString(
        AppConstants.storageCachedConfig,
        cipherText,
      );
    } catch (_) {
      SafeLog.d('[AppConfigService] 本地加密快取寫入失敗');
    }
  }
}
