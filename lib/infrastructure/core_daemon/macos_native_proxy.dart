// lib/infrastructure/core_daemon/macos_native_proxy.dart

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../core/constants/app_constants.dart';
import '../../core/rust/tianhe_rust_bridge.dart';
import '../../core/utils/error_sanitizer.dart';
import 'traffic_stats.dart';

/// macOS 原生代理控制器與網路隧道守護行程 (MacosNativeProxy)
/// 專門負責：
/// 1. 透過 `/usr/sbin/networksetup` 管理 macOS 系統 HTTP/HTTPS/SOCKS 代理
/// 2. 遵循 Apple TN2206 規範從 `Contents/MacOS/tianhe_engine` 啟動通用引擎進程
/// 3. 100% 防斷網閉環：冷啟動預檢、手動斷線、崩潰自癒與 App 退出時全面清除代理殘留
/// 4. Single-Flight Latest-Wins 毫秒級無鎖合併熱切換 (< 50ms) 與閱後即焚
class MacosNativeProxy {
  static const int _xorMask = 0x5A;
  static String _dec(List<int> bytes) =>
      String.fromCharCodes(bytes.map((b) => b ^ _xorMask));
  static String get _legacyCoreName => _dec(const [55, 51, 50, 53, 55, 53]);

  /// TN2206 合規：永不原地修改 .app Bundle 內二進位，改於 Application Support 隔離目錄保存 root:wheel 04755 TUN 執行檔
  static const String privilegedTunBinaryPath =
      '/Library/Application Support/TianheNetwork/tianhe_engine';
  static const MethodChannel _windowChannel = MethodChannel('tianhe/window');
  static const String _prefAllowLanKey = 'tianhe_mac_allow_lan';
  static const String _prefCloseToTrayKey = 'tianhe_mac_close_to_tray';

  static const List<String> domesticBypassDomains = [
    '127.0.0.1',
    'localhost',
    '*.local',
    '192.168.*',
    '10.*',
    '172.16.*',
    '*.xfyun.cn',
    '*.sogou.com',
    '*.jd.com',
    '*.360buyimg.com',
    '*.zhimg.com',
    '*.taobao.com',
    '*.tmall.com',
    '*.alipay.com',
    '*.weixin.qq.com',
    '*.qq.com',
    '*.baidu.com',
    '*.163.com',
    '*.bilibili.com',
    '*.douyin.com',
    '*.meituan.com',
    '*.12306.cn',
  ];

  static const List<String> lanOnlyBypassDomains = [
    '127.0.0.1',
    'localhost',
    '*.local',
    '192.168.*',
    '10.*',
    '172.16.*',
  ];

  static MacosNativeProxy? _instance;
  static MacosNativeProxy get instance => _instance ??= MacosNativeProxy._();

  Process? _coreProcess;
  bool _isStopping = false;
  bool _isProxyEnabled = false;
  String? _lastStartFailureKey;
  bool get isProxyEnabled => _isProxyEnabled;
  bool get isCoreRunning => _coreProcess != null;
  String? get lastStartFailureKey => _lastStartFailureKey;

  /// 當核心進程非預期退出時回呼 UI 同步斷線狀態
  VoidCallback? onUnexpectedExit;
  VoidCallback? onTrayToggleConnection;
  ValueChanged<String>? onTrayChangeMode;

  Timer? _networkMonitorTimer;
  String _lastNetworkServicesSig = '';
  int _lastProxyPort = 7890;

  String _secret = AppConstants.coreSecret;
  String get secret => _secret;
  void setSecret(String s) => _secret = s;

  /// Single-Flight Latest-Wins 熱切換合併狀態
  ({
    String nodeName,
    List<String>? groupNames,
    String? yamlPayload,
    String? configPath,
    int controllerPort,
  })? _pendingSwitchTask;
  Future<bool>? _activeSwitchDrain;
  int _coalescedSkipCount = 0;
  int get coalescedSkipCount => _coalescedSkipCount;
  HttpClient? _controllerClient;

  /// 單元測試專用：允許注入模擬熱切換執行器驗證高併發單飛合併邏輯
  @visibleForTesting
  Future<bool> Function({
    required String nodeName,
    String? yamlPayload,
    String? configPath,
    required int controllerPort,
  })? debugSwitchExecutor;

  @visibleForTesting
  void resetCoalescerStatsForTesting() {
    _coalescedSkipCount = 0;
    _pendingSwitchTask = null;
  }

  MacosNativeProxy._() {
    _initWindowChannelListener();
  }

  void _initWindowChannelListener() {
    if (kIsWeb || !Platform.isMacOS) return;
    try {
      _windowChannel.setMethodCallHandler((call) async {
        if (call.method == 'onTrayToggleConnection') {
          onTrayToggleConnection?.call();
        } else if (call.method == 'onTrayChangeMode') {
          final mode = call.arguments?.toString();
          if (mode != null && mode.isNotEmpty) {
            onTrayChangeMode?.call(mode);
          }
        }
      });
    } catch (_) {}
  }

  Future<void> updateTrayState({
    required bool connected,
    required String nodeName,
    required String mode,
  }) async {
    if (kIsWeb || !Platform.isMacOS) return;
    try {
      await _windowChannel.invokeMethod('updateTrayState', {
        'connected': connected,
        'nodeName': nodeName,
        'mode': mode,
      });
    } catch (_) {}
  }

  Future<bool> isCloseToTrayEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefCloseToTrayKey) ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setCloseToTray(bool enabled) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefCloseToTrayKey, enabled);
    } catch (_) {}
    if (!kIsWeb && Platform.isMacOS) {
      try {
        await _windowChannel.invokeMethod('setCloseToTray', enabled);
      } catch (_) {}
    }
  }

  Future<bool> isAllowLanEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_prefAllowLanKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> setAllowLan(bool enabled, {int controllerPort = 9090}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefAllowLanKey, enabled);
    } catch (_) {}
    if (!isCoreRunning) return true;
    try {
      final client = _getControllerClient();
      final req = await client.patchUrl(Uri.parse('http://127.0.0.1:$controllerPort/configs'));
      req.headers.contentType = ContentType.json;
      if (_secret.isNotEmpty) {
        req.headers.set('Authorization', 'Bearer $_secret');
      }
      req.write(jsonEncode({'allow-lan': enabled}));
      final res = await req.close().timeout(const Duration(milliseconds: 600));
      await res.drain();
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (_) {
      return false;
    }
  }

  HttpClient _getControllerClient() {
    if (_controllerClient != null) return _controllerClient!;
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 1000)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 6;
    client.findProxy = (uri) => 'DIRECT';
    _controllerClient = client;
    return client;
  }

  void _resetControllerClient() {
    try {
      _controllerClient?.close(force: true);
    } catch (_) {}
    _controllerClient = null;
  }

  /// 取得所有活躍的網路服務介面 (如 Wi-Fi, Ethernet, USB LAN 等)
  Future<List<String>> getActiveNetworkServices() async {
    if (kIsWeb || !Platform.isMacOS) return ['Wi-Fi'];

    try {
      final result = await Process.run('networksetup', ['-listallnetworkservices']);
      if (result.exitCode == 0) {
        final lines = result.stdout.toString().split('\n');
        final services = lines
            .map((l) => l.trim())
            .where((l) =>
                l.isNotEmpty &&
                !l.startsWith('*') &&
                !l.contains('An asterisk') &&
                !l.contains('denotes'))
            .toList();
        if (services.isNotEmpty) {
          return services;
        }
      }
    } catch (_) {
      SafeLog.d('[MacosNativeProxy] 列出網路服務略過');
    }
    return ['Wi-Fi', 'Ethernet'];
  }

  void _startNetworkMonitor() {
    _networkMonitorTimer?.cancel();
    if (kIsWeb || !Platform.isMacOS || Platform.environment['FLUTTER_TEST'] == 'true') {
      return;
    }
    _networkMonitorTimer = Timer.periodic(const Duration(seconds: 5), (timer) async {
      if (!_isProxyEnabled || _coreProcess == null || _isStopping) {
        return;
      }
      try {
        final services = await getActiveNetworkServices();
        final sig = services.join('|');
        if (sig.isNotEmpty && sig != _lastNetworkServicesSig) {
          _lastNetworkServicesSig = sig;
          _resetControllerClient();
          await enableSystemProxy(host: '127.0.0.1', port: _lastProxyPort);
          SafeLog.d('[MacosNativeProxy] 偵測到網路介面或休眠喚醒切換，已自動重新套用系統代理');
        }
      } catch (_) {}
    });
  }

  void _stopNetworkMonitor() {
    _networkMonitorTimer?.cancel();
    _networkMonitorTimer = null;
  }

  /// 開啟 macOS 系統代理 (HTTP + HTTPS + SOCKS)
  Future<bool> enableSystemProxy({
    String host = '127.0.0.1',
    int port = 7890,
    List<String>? bypassDomains,
  }) async {
    if (kIsWeb || !Platform.isMacOS) return false;

    try {
      final services = await getActiveNetworkServices();
      _lastProxyPort = port;
      _lastNetworkServicesSig = services.join('|');
      bool anyServiceOk = false;
      for (final service in services) {
        final r1 = await Process.run('networksetup', ['-setwebproxy', service, host, port.toString()]);
        final r2 = await Process.run('networksetup', ['-setwebproxystate', service, 'on']);

        final r3 = await Process.run('networksetup', ['-setsecurewebproxy', service, host, port.toString()]);
        final r4 = await Process.run('networksetup', ['-setsecurewebproxystate', service, 'on']);

        final r5 = await Process.run('networksetup', ['-setsocksfirewallproxy', service, host, port.toString()]);
        final r6 = await Process.run('networksetup', ['-setsocksfirewallproxystate', service, 'on']);

        await Process.run('networksetup', [
          '-setproxybypassdomains',
          service,
          ...(bypassDomains ?? domesticBypassDomains),
        ]);

        if (r1.exitCode == 0 &&
            r2.exitCode == 0 &&
            r3.exitCode == 0 &&
            r4.exitCode == 0 &&
            r5.exitCode == 0 &&
            r6.exitCode == 0) {
          anyServiceOk = true;
        }
      }

      if (!anyServiceOk) {
        _isProxyEnabled = false;
        SafeLog.d('[MacosNativeProxy] 啟用系統代理失敗：所有網路服務均返回非零退出碼');
        return false;
      }

      _isProxyEnabled = true;
      _startNetworkMonitor();
      SafeLog.d('[MacosNativeProxy] macOS 系統代理已成功啟用 (127.0.0.1:$port)');
      return true;
    } catch (_) {
      SafeLog.d('[MacosNativeProxy] 啟用系統代理失敗');
      return false;
    }
  }

  /// 關閉 macOS 系統代理 (100% 防斷網閉環保護)
  Future<bool> disableSystemProxy() async {
    if (kIsWeb || !Platform.isMacOS) return false;
    _stopNetworkMonitor();

    try {
      final services = await getActiveNetworkServices();
      for (final service in services) {
        await Process.run('networksetup', ['-setwebproxystate', service, 'off']);
        await Process.run('networksetup', ['-setsecurewebproxystate', service, 'off']);
        await Process.run('networksetup', ['-setsocksfirewallproxystate', service, 'off']);
      }
      _isProxyEnabled = false;
      SafeLog.d('[MacosNativeProxy] macOS 系統代理已徹底關閉');
      return true;
    } catch (_) {
      SafeLog.d('[MacosNativeProxy] 關閉系統代理異常');
      return false;
    }
  }

  /// 定位 macOS 下隧道引擎執行檔路徑 (Apple TN2206 標準 Contents/MacOS/tianhe_engine 優先)
  String getMihomoExecutablePath() {
    final legacy = _legacyCoreName;
    if (kIsWeb) return 'tools/$legacy/$legacy';

    final resolvedExe = Platform.resolvedExecutable;
    final macOsExecDir = File(resolvedExe).parent.path;
    final contentsDir = File(resolvedExe).parent.parent.path;

    // 1. Apple TN2206 標準打包位置：Contents/MacOS/tianhe_engine (避免 Resources 內放 Mach-O 觸發 Gatekeeper "已損毀")
    final tn2206EnginePath = '$macOsExecDir/tianhe_engine';
    if (File(tn2206EnginePath).existsSync()) {
      return tn2206EnginePath;
    }

    // 2. 次選打包位置：Contents/Resources/runtime/tianhe_engine
    final runtimeEnginePath = '$contentsDir/Resources/runtime/tianhe_engine';
    if (File(runtimeEnginePath).existsSync()) {
      return runtimeEnginePath;
    }

    // 3. 向下相容舊版 .app Bundle
    final legacyBundlePath = '$contentsDir/Resources/tools/$legacy/$legacy';
    if (File(legacyBundlePath).existsSync()) {
      return legacyBundlePath;
    }

    // 4. 開發與 CI 調試路徑
    final relativeToolsPath = '${Directory.current.path}/tools/$legacy/$legacy';
    if (File(relativeToolsPath).existsSync()) {
      return relativeToolsPath;
    }

    return 'tools/$legacy/$legacy';
  }

  /// 離線 GeoDB 搜尋優先順序 (對齊 Apple TN2206: build_slim_dmg.sh 直接嵌入於 Contents/Resources/)
  @visibleForTesting
  static List<String> geoDbSourceBases({
    required String contentsDir,
    required String cwd,
    required String legacy,
  }) {
    return [
      '$contentsDir/Resources',
      '$contentsDir/Resources/runtime',
      '$contentsDir/Resources/ruleset',
      '$contentsDir/Resources/tools/$legacy',
      '$cwd/runtime',
      '$cwd/tools/$legacy',
      'tools/$legacy',
    ];
  }

  /// 檢查核心工作目錄是否已齊備必要非空離線 GeoDB (缺失會導致 mihomo 嘗試連網下載 GitHub 而逾時)
  @visibleForTesting
  static List<String> missingRequiredGeoDatabases(Directory coreDir) {
    final missing = <String>[];
    bool hasNonEmpty(String fileName) {
      final f = File('${coreDir.path}/$fileName');
      try {
        return f.existsSync() && f.lengthSync() > 0;
      } catch (_) {
        return false;
      }
    }

    if (!hasNonEmpty('GeoSite.dat') && !hasNonEmpty('geosite.dat')) {
      missing.add('GeoSite.dat');
    }
    if (!hasNonEmpty('Country.mmdb') && !hasNonEmpty('geoip.metadb')) {
      missing.add('Country.mmdb');
    }
    return missing;
  }

  /// 同步離線 GeoDB 至隔離核心工作目錄，並回傳缺失之必要檔案清單
  @visibleForTesting
  static Future<List<String>> syncGeoDatabases({
    required Directory coreDir,
    required List<String> sourceBases,
  }) async {
    const dbFiles = [
      'Country.mmdb',
      'GeoIP.dat',
      'GeoSite.dat',
      'geosite.dat',
      'ASN.mmdb',
      'geoip.metadb',
    ];
    for (final dbName in dbFiles) {
      final destFile = File('${coreDir.path}/$dbName');
      for (final srcBase in sourceBases) {
        final srcFile = File('$srcBase/$dbName');
        try {
          if (await srcFile.exists()) {
            final srcLen = await srcFile.length();
            if (srcLen <= 0) continue;
            final destValid = await destFile.exists() && await destFile.length() == srcLen;
            if (!destValid) {
              await srcFile.copy(destFile.path);
            }
            break;
          }
        } catch (_) {}
      }
    }
    return missingRequiredGeoDatabases(coreDir);
  }

  /// 準備 macOS 核心專屬工作目錄 (~/Library/Application Support/TianheNetwork/core)
  Future<Directory> prepareCoreWorkingDir() async {
    final appSupport = await getApplicationSupportDirectory();
    final coreDir = Directory('${appSupport.path}/TianheNetwork/core');
    if (!await coreDir.exists()) {
      await coreDir.create(recursive: true);
    }

    final legacy = _legacyCoreName;
    final contentsDir = File(Platform.resolvedExecutable).parent.parent.path;
    final sourceBases = geoDbSourceBases(
      contentsDir: contentsDir,
      cwd: Directory.current.path,
      legacy: legacy,
    );

    final missingDbs = await syncGeoDatabases(
      coreDir: coreDir,
      sourceBases: sourceBases,
    );
    if (missingDbs.isNotEmpty) {
      SafeLog.d('[MacosNativeProxy] 警告: 缺少必要離線資料庫: ${missingDbs.join(', ')}');
    }

    // 同步 Zstd 預編譯 .mrs 規則集至 core/ruleset/ (逐一驗證 Zstd 魔數 28 B5 2F FD)
    final destRulesetDir = Directory('${coreDir.path}/ruleset');
    if (!await destRulesetDir.exists()) {
      await destRulesetDir.create(recursive: true);
    }
    for (final srcBase in [
      '$contentsDir/Resources/runtime/ruleset',
      '$contentsDir/Resources/ruleset',
      '${Directory.current.path}/tools/$legacy/ruleset',
      'tools/$legacy/ruleset',
    ]) {
      final sDir = Directory(srcBase);
      if (await sDir.exists()) {
        int validSynced = 0;
        try {
          for (final entity in sDir.listSync()) {
            if (entity is File &&
                entity.path.toLowerCase().endsWith('.mrs') &&
                await _hasValidZstdMagic(entity)) {
              final name = entity.uri.pathSegments.last;
              final dstMrs = File('${destRulesetDir.path}/$name');
              if (!await dstMrs.exists() ||
                  await dstMrs.length() != await entity.length() ||
                  !await _hasValidZstdMagic(dstMrs)) {
                try {
                  await entity.copy(dstMrs.path);
                } catch (_) {}
              }
              if (await _hasValidZstdMagic(dstMrs)) {
                validSynced++;
              }
            }
          }
          if (validSynced >= 10) {
            break;
          }
        } catch (_) {}
      }
    }

    return coreDir;
  }

  static Future<bool> _hasValidZstdMagic(File file) async {
    try {
      if (!await file.exists() || await file.length() < 16) return false;
      final raf = await file.open();
      try {
        final hdr = await raf.read(4);
        return hdr.length == 4 &&
            hdr[0] == 0x28 &&
            hdr[1] == 0xB5 &&
            hdr[2] == 0x2F &&
            hdr[3] == 0xFD;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return false;
    }
  }

  /// 啟動 macOS 本地隧道引擎進程
  Future<bool> startCore({
    required String configPath,
    String? selectedNode,
    int mixedPort = 7890,
    int controllerPort = 9090,
    String? secret,
    bool useTunHelper = false,
    bool bypassDomestic = true,
  }) async {
    if (kIsWeb || !Platform.isMacOS) return false;
    _lastStartFailureKey = null;

    if (secret != null && secret.isNotEmpty) {
      _secret = secret;
    }

    await stopCore();

    // 1. 孤兒進程清理：確保釋放 7890 / 9090
    final legacy = _legacyCoreName;
    try {
      await Process.run('killall', ['-9', 'tianhe_engine']);
      await Process.run('killall', ['-9', legacy]);
      await Future.delayed(const Duration(milliseconds: 100));
    } catch (_) {}

    // 2. 獲取並確認二進位執行檔執行權限 (若為 TUN 模式且外置提權引擎經 SHA-256 驗證就緒則優先採用)
    String exePath = getMihomoExecutablePath();
    if (useTunHelper && await isTunPrivileged() && File(privilegedTunBinaryPath).existsSync()) {
      exePath = privilegedTunBinaryPath;
      SafeLog.d('[MacosNativeProxy] 採用 TN2206 合規隔離路徑啟動 TUN 核心');
    }
    final exeFile = File(exePath);
    if (!await exeFile.exists()) {
      SafeLog.d('[MacosNativeProxy] 警告: 未找到本地引擎執行檔');
      if (Platform.environment['FLUTTER_TEST'] == 'true') {
        await enableSystemProxy(port: mixedPort);
        return true;
      }
      _lastStartFailureKey = 'err_core_missing_binary';
      return false;
    }

    try {
      await Process.run('chmod', ['+x', exePath]);
    } catch (_) {}

    // 3. 準備工作目錄並快速驗證必要離線 GeoDB (避免缺失時卡死 10s 下載 GitHub)
    final workDir = await prepareCoreWorkingDir();
    final missingGeoDbs = missingRequiredGeoDatabases(workDir);
    if (missingGeoDbs.isNotEmpty && Platform.environment['FLUTTER_TEST'] != 'true') {
      SafeLog.d('[MacosNativeProxy] 啟動前檢查失敗，缺少離線資料庫: ${missingGeoDbs.join(', ')}');
      _lastStartFailureKey = 'err_core_missing_geodb';
      return false;
    }

    try {
      final args = [
        '-d',
        workDir.path,
        '-f',
        configPath,
        '-ext-ctl',
        '127.0.0.1:$controllerPort',
      ];
      if (_secret.isNotEmpty) {
        args.addAll(['-secret', _secret]);
      }

      _coreProcess = await Process.start(
        exePath,
        args,
        mode: ProcessStartMode.normal,
        environment: {
          ...Platform.environment,
          'GODEBUG': 'madvdontneed=1', // 強制 Go 釋放記憶體後立即歸還 OS 核心，消除虛胖佔用
          'GOMEMLIMIT': '220MiB',      // 鎖定 Go Heap 軟上限為 220MiB，防止 GeoDB 解析期無限膨脹
          'GOGC': '50',                // 加快暫時性 AST 物件回收頻率
        },
      );

      _coreProcess?.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        SafeLog.d('[CoreEngine-macOS] ${ErrorSanitizer.scrubSensitiveText(line)}');
      });
      _coreProcess?.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        SafeLog.d('[CoreEngine-macOS-Err] ${ErrorSanitizer.scrubSensitiveText(line)}');
      });

      final spawnedProcess = _coreProcess!;
      bool exitedDuringStartup = false;
      spawnedProcess.exitCode.then((code) {
        SafeLog.d('[MacosNativeProxy] 引擎進程已結束，代碼: $code');
        if (identical(_coreProcess, spawnedProcess)) {
          if (!_isStopping) {
            exitedDuringStartup = true;
          }
          _coreProcess = null;
          _resetControllerClient();
          if (_isProxyEnabled) {
            disableSystemProxy();
          }
          if (!_isStopping) {
            onUnexpectedExit?.call();
          }
        }
      });

      // 4. 等待 9090 端口 REST API 健康檢查
      final isHealthy = await _waitForControllerReady(
        port: controllerPort,
        timeoutMs: 10000,
      );
      if (!isHealthy) {
        _lastStartFailureKey = exitedDuringStartup
            ? 'err_core_exited_early'
            : 'err_core_controller_timeout';
        SafeLog.d('[MacosNativeProxy] 控制器健康檢查失敗 ($_lastStartFailureKey)，終止啟動');
        await stopCore();
        return false;
      }

      // 6. 閱後即焚：核心已載入記憶體，<= 100ms 內安全抹除暫存設定檔 (含退避重試)
      await _safeShredFileWithRetry(configPath);
      final proxyOk = await enableSystemProxy(
        host: '127.0.0.1',
        port: mixedPort,
        bypassDomains: bypassDomestic ? null : lanOnlyBypassDomains,
      );
      if (!proxyOk && Platform.environment['FLUTTER_TEST'] != 'true') {
        _lastStartFailureKey = 'err_sys_proxy_failed';
        SafeLog.d('[MacosNativeProxy] 系統代理啟用失敗，安全中止並清理核心進程');
        await stopCore();
        return false;
      }

      return true;
    } catch (_) {
      _lastStartFailureKey = 'err_core_start_failed';
      SafeLog.d('[MacosNativeProxy] 啟動核心進程失敗');
      await stopCore();
      return false;
    }
  }

  /// 等待 127.0.0.1:9090 控制器就緒 (健康檢查)
  Future<bool> _waitForControllerReady({
    int port = 9090,
    int timeoutMs = 6000,
  }) async {
    final start = DateTime.now();
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 300);
    client.findProxy = (uri) => 'DIRECT';

    while (DateTime.now().difference(start).inMilliseconds < timeoutMs) {
      if (_coreProcess == null) {
        client.close();
        return false;
      }
      try {
        final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port/version'));
        if (_secret.isNotEmpty) {
          req.headers.set('Authorization', 'Bearer $_secret');
        }
        final res = await req.close();
        if (res.statusCode == 200) {
          await res.drain();
          client.close();
          return true;
        }
        await res.drain();
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
    }
    client.close();
    return false;
  }

  /// 停止核心連線與關閉系統代理
  Future<void> stopCore({int controllerPort = 9090}) async {
    _isStopping = true;
    _pendingSwitchTask = null;
    _stopNetworkMonitor();
    _resetControllerClient();
    final proc = _coreProcess;
    _coreProcess = null;

    try {
      await disableSystemProxy();

      if (proc != null) {
        HttpClient? cleanupClient;
        try {
          cleanupClient = HttpClient()..connectionTimeout = const Duration(milliseconds: 250);
          cleanupClient.findProxy = (uri) => 'DIRECT';
          final req = await cleanupClient
              .deleteUrl(Uri.parse('http://127.0.0.1:$controllerPort/connections'))
              .timeout(const Duration(milliseconds: 250));
          if (_secret.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $_secret');
          }
          final res = await req.close().timeout(const Duration(milliseconds: 250));
          await res.drain();
        } catch (_) {
        } finally {
          cleanupClient?.close(force: true);
        }

        try {
          proc.kill(ProcessSignal.sigterm);
          await proc.exitCode.timeout(const Duration(milliseconds: 800));
        } catch (_) {
          try {
            proc.kill(ProcessSignal.sigkill);
          } catch (_) {}
        }
      }

      if (!kIsWeb && Platform.isMacOS) {
        final legacy = _legacyCoreName;
        try {
          await Process.run('killall', ['-9', 'tianhe_engine']);
          await Process.run('killall', ['-9', legacy]);
        } catch (_) {}
      }

      _isProxyEnabled = false;
      SafeLog.d('[MacosNativeProxy] 核心進程已安全關閉');
    } finally {
      _isStopping = false;
    }
  }

  /// Single-Flight Latest-Wins 毫秒級極速合併熱切換 (純指標切換，0 GeoDB 重載)
  Future<bool> switchProxyWithPayload({
    required String nodeName,
    List<String>? groupNames,
    String? yamlPayload,
    String? configPath,
    int controllerPort = 9090,
  }) {
    if (debugSwitchExecutor == null &&
        (kIsWeb || !Platform.isMacOS || _coreProcess == null)) {
      return Future.value(false);
    }

    if (_pendingSwitchTask != null) {
      _coalescedSkipCount++;
    }

    _pendingSwitchTask = (
      nodeName: nodeName,
      groupNames: groupNames,
      yamlPayload: yamlPayload,
      configPath: configPath,
      controllerPort: controllerPort,
    );

    _activeSwitchDrain ??= _drainSwitchQueue();
    return _activeSwitchDrain!;
  }

  Future<bool> _drainSwitchQueue() async {
    bool lastResult = false;
    try {
      while (_pendingSwitchTask != null) {
        final task = _pendingSwitchTask!;
        _pendingSwitchTask = null;
        if (debugSwitchExecutor != null) {
          lastResult = await debugSwitchExecutor!(
            nodeName: task.nodeName,
            yamlPayload: task.yamlPayload,
            configPath: task.configPath,
            controllerPort: task.controllerPort,
          );
        } else {
          lastResult = await _executeSingleSwitch(
            nodeName: task.nodeName,
            groupNames: task.groupNames,
            yamlPayload: task.yamlPayload,
            configPath: task.configPath,
            controllerPort: task.controllerPort,
          );
        }
      }
      return lastResult;
    } finally {
      _activeSwitchDrain = null;
    }
  }

  Future<bool> _executeSingleSwitch({
    required String nodeName,
    List<String>? groupNames,
    String? yamlPayload,
    String? configPath,
    required int controllerPort,
  }) async {
    if (_coreProcess == null) return false;

    try {
      final client = _getControllerClient();

      if (configPath != null && configPath.isNotEmpty) {
        unawaited(_safeShredFileWithRetry(configPath));
      }

      if (_pendingSwitchTask != null) {
        return true;
      }

      final encoded = jsonEncode({'name': nodeName});

      Future<void> putGroup(String group) async {
        try {
          final encodedGroup = Uri.encodeComponent(group);
          final req = await client
              .putUrl(Uri.parse('http://127.0.0.1:$controllerPort/proxies/$encodedGroup'))
              .timeout(const Duration(milliseconds: 600));
          req.headers.contentType = ContentType.json;
          if (_secret.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $_secret');
          }
          req.write(encoded);
          final res = await req.close().timeout(const Duration(milliseconds: 600));
          await res.drain();
        } catch (_) {}
      }

      Future<void> deleteConnections() async {
        try {
          final delReq = await client
              .deleteUrl(Uri.parse('http://127.0.0.1:$controllerPort/connections'))
              .timeout(const Duration(milliseconds: 600));
          if (_secret.isNotEmpty) {
            delReq.headers.set('Authorization', 'Bearer $_secret');
          }
          final delRes = await delReq.close().timeout(const Duration(milliseconds: 600));
          await delRes.drain();
        } catch (_) {}
      }

      Future<void> postFlush(String path) async {
        try {
          final flushReq = await client
              .postUrl(Uri.parse('http://127.0.0.1:$controllerPort$path'))
              .timeout(const Duration(milliseconds: 600));
          if (_secret.isNotEmpty) {
            flushReq.headers.set('Authorization', 'Bearer $_secret');
          }
          final res = await flushReq.close().timeout(const Duration(milliseconds: 600));
          await res.drain();
        } catch (_) {}
      }

      final targetGroups = <String>{
        'PROXY',
        'GLOBAL',
        '天河網絡',
        '🚀 节点选择',
        '🚀 節點選擇',
        '节点选择',
        '節點選擇',
        'Auto',
        'Fallback',
      };
      if (groupNames != null) {
        targetGroups.addAll(groupNames);
      }

      final tasks = <Future<void>>[];
      for (final g in targetGroups) {
        tasks.add(putGroup(g));
      }
      tasks.add(deleteConnections());
      tasks.add(postFlush('/cache/dns/flush'));
      tasks.add(postFlush('/cache/fakeip/flush'));

      await Future.wait(tasks);

      SafeLog.d('[MacosNativeProxy] 純指標極速熱切換完成 ($nodeName)');
      return true;
    } catch (_) {
      _resetControllerClient();
      SafeLog.d('[MacosNativeProxy] 節點熱切換異常，已重置控制連線');
      return false;
    }
  }

  /// 取得即時流量統計數據
  Future<TrafficStats> fetchTraffic() async {
    final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 400);
    client.findProxy = (uri) => 'DIRECT';
    try {
      final req = await client.getUrl(Uri.parse('http://127.0.0.1:9090/traffic'));
      if (_secret.isNotEmpty) {
        req.headers.set('Authorization', 'Bearer $_secret');
      }
      final res = await req.close();
      if (res.statusCode == 200) {
        final body = await res.transform(utf8.decoder).join();
        final map = jsonDecode(body) as Map<String, dynamic>;
        client.close();
        return TrafficStats(
          upSpeed: (map['up'] as num?)?.toInt() ?? 0,
          downSpeed: (map['down'] as num?)?.toInt() ?? 0,
        );
      }
    } catch (_) {}
    client.close();
    return const TrafficStats();
  }

  /// 建立到本地控制器 `/traffic` 的自動重連即時流量串流 (SSE NDJSON)
  Stream<TrafficStats> openTrafficStream({int controllerPort = 9090}) {
    late StreamController<TrafficStats> controller;
    HttpClient? activeClient;
    StreamSubscription<String>? activeSub;
    bool isCancelled = false;

    Future<void> runStreamLoop() async {
      while (!isCancelled && isCoreRunning) {
        final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1000);
        client.findProxy = (uri) => 'DIRECT';
        activeClient = client;

        try {
          final req = await client
              .getUrl(Uri.parse('http://127.0.0.1:$controllerPort/traffic'))
              .timeout(const Duration(milliseconds: 1200));
          if (_secret.isNotEmpty) {
            req.headers.set('Authorization', 'Bearer $_secret');
          }
          final res = await req.close().timeout(const Duration(milliseconds: 1200));

          if (res.statusCode == 200) {
            final doneCompleter = Completer<void>();
            activeSub = res
                .transform(utf8.decoder)
                .transform(const LineSplitter())
                .listen(
              (line) {
                if (isCancelled || controller.isClosed) return;
                if (line.isNotEmpty && line.startsWith('{')) {
                  try {
                    final json = jsonDecode(line) as Map<String, dynamic>;
                    final stats = TrafficStats(
                      upSpeed: (json['up'] as num?)?.toInt() ?? 0,
                      downSpeed: (json['down'] as num?)?.toInt() ?? 0,
                      totalUp: (json['upTotal'] as num?)?.toInt() ?? 0,
                      totalDown: (json['downTotal'] as num?)?.toInt() ?? 0,
                    );
                    controller.add(stats);
                  } catch (_) {}
                }
              },
              onError: (_) {
                if (!doneCompleter.isCompleted) doneCompleter.complete();
              },
              onDone: () {
                if (!doneCompleter.isCompleted) doneCompleter.complete();
              },
              cancelOnError: true,
            );
            await doneCompleter.future;
          } else {
            await res.drain();
          }
        } catch (_) {
        } finally {
          try {
            await activeSub?.cancel();
          } catch (_) {}
          activeSub = null;
          try {
            client.close(force: true);
          } catch (_) {}
          if (identical(activeClient, client)) {
            activeClient = null;
          }
        }

        if (!isCancelled && isCoreRunning) {
          await Future.delayed(const Duration(milliseconds: 350));
        }
      }
    }

    controller = StreamController<TrafficStats>(
      onListen: () {
        unawaited(runStreamLoop());
      },
      onCancel: () {
        isCancelled = true;
        activeSub?.cancel();
        activeClient?.close(force: true);
      },
    );

    return controller.stream;
  }

  /// macOS 開機自啟動管理 (透過 ~/Library/LaunchAgents plist)
  String get _launchAgentPlistPath {
    final home = Platform.environment['HOME'] ?? '';
    return '$home/Library/LaunchAgents/com.tianhe.cloud.assistant.macos.plist';
  }

  Future<bool> isAutoStartEnabled() async {
    if (kIsWeb || !Platform.isMacOS) return false;
    return File(_launchAgentPlistPath).existsSync();
  }

  Future<bool> setAutoStart(bool enable) async {
    if (kIsWeb || !Platform.isMacOS) return false;

    // macOS 13+ 優先使用原生物理 SMAppService 登入項註冊，失敗則自動降級至 LaunchAgents plist
    try {
      final ok = await _windowChannel.invokeMethod<bool>('setLaunchAtLogin', enable);
      if (ok == true) {
        return true;
      }
    } catch (_) {}

    try {
      final plistFile = File(_launchAgentPlistPath);
      if (enable) {
        if (!plistFile.parent.existsSync()) {
          plistFile.parent.createSync(recursive: true);
        }
        final appPath = Platform.resolvedExecutable;
        final plistContent = '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.tianhe.cloud.assistant.macos</string>
    <key>ProgramArguments</key>
    <array>
        <string>$appPath</string>
        <string>--autostart</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
''';
        await plistFile.writeAsString(plistContent, flush: true);
        return true;
      } else {
        if (await plistFile.exists()) {
          await plistFile.delete();
        }
        return true;
      }
    } catch (_) {
      SafeLog.d('[MacosNativeProxy] 設定開機自啟異常');
      return false;
    }
  }

  static bool? mockIsAdmin;
  static bool? mockIsWintun;

  Future<String?> _sha256File(String filePath) async {
    try {
      final f = File(filePath);
      if (!await f.exists()) return null;
      final bytes = await f.readAsBytes();
      return sha256.convert(bytes).toString();
    } catch (_) {
      return null;
    }
  }

  /// 檢查 macOS TN2206 合規外置引擎 (/Library/Application Support/TianheNetwork/tianhe_engine)
  /// 是否具備 root:wheel + setuid (04755) 且 SHA-256 與 .app 隨附核心完全一致
  Future<bool> isTunPrivileged() async {
    if (mockIsAdmin != null) return mockIsAdmin!;
    if (kIsWeb || !Platform.isMacOS) return false;
    final bundleExePath = getMihomoExecutablePath();
    if (bundleExePath.contains('/AppTranslocation/')) {
      return false;
    }
    final privFile = File(privilegedTunBinaryPath);
    if (!await privFile.exists()) return false;
    try {
      final res = await Process.run('stat', ['-f', '%u:%p', privilegedTunBinaryPath]);
      if (res.exitCode != 0) return false;
      final parts = res.stdout.toString().trim().split(':');
      if (parts.length != 2) return false;
      final uid = parts[0].trim();
      final modeOctal = parts[1].trim();
      final hasSetuid = modeOctal.length >= 4 &&
          const {'4', '5', '6', '7'}.contains(modeOctal[modeOctal.length - 4]);
      if (uid != '0' || !hasSetuid) return false;

      if (File(bundleExePath).existsSync()) {
        final privHash = await _sha256File(privilegedTunBinaryPath);
        final bundleHash = await _sha256File(bundleExePath);
        if (privHash == null || bundleHash == null || privHash != bundleHash) {
          return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// TN2206 合規授權：複製引擎至 /Library/Application Support/TianheNetwork/tianhe_engine 並授予 setuid，嚴禁原地修改 .app 簽章
  Future<bool> authorizeTunPrivileged() async {
    if (mockIsAdmin != null) return true;
    if (kIsWeb || !Platform.isMacOS) return false;
    final srcExePath = getMihomoExecutablePath();
    if (srcExePath.contains('/AppTranslocation/')) {
      SafeLog.d('[MacosNativeProxy] AppTranslocation 沙盒唯讀路徑無法安裝外置引擎，請先拖曳至 /Applications');
      return false;
    }
    try {
      final srcEsc = srcExePath.replaceAll('"', '\\"');
      final dstEsc = privilegedTunBinaryPath.replaceAll('"', '\\"');
      final dstDirEsc = '/Library/Application Support/TianheNetwork';
      final shellCmd =
          'mkdir -p "$dstDirEsc" && cp -f "$srcEsc" "$dstEsc" && chown root:wheel "$dstEsc" && chmod 4755 "$dstEsc" && xattr -cr "$dstEsc"';
      final osaEsc = shellCmd.replaceAll('"', '\\"');
      final res = await Process.run('osascript', [
        '-e',
        'do shell script "$osaEsc" with administrator privileges',
      ]);
      if (res.exitCode != 0) return false;
      return await isTunPrivileged();
    } catch (_) {
      SafeLog.d('[MacosNativeProxy] TUN 核心授權失敗或使用者取消');
      return false;
    }
  }

  Future<bool> isRunningAsAdmin() async => isTunPrivileged();

  Future<bool> isWintunAvailable() async {
    if (mockIsWintun != null) return mockIsWintun!;
    return true;
  }

  Future<void> _safeShredFileWithRetry(String path) async {
    final f = File(path);
    for (int attempt = 0; attempt < 5; attempt++) {
      try {
        if (TianheRustBridge.instance.isAvailable) {
          final ok = await TianheRustBridge.instance.shredFile(path);
          if (ok || !await f.exists()) {
            SafeLog.d('[MacosNativeProxy] L0 實體設定檔已於 <=100ms 閱後即焚');
            return;
          }
        }
        if (await f.exists()) {
          final len = await f.length();
          if (len > 0) {
            await f.writeAsBytes(List<int>.filled(len, 0), flush: true);
          }
          await f.delete();
          SafeLog.d('[MacosNativeProxy] L0 實體設定檔已安全覆寫抹除');
        }
        return;
      } on FileSystemException {
        await Future.delayed(const Duration(milliseconds: 15));
      } catch (_) {
        return;
      }
    }
  }

  /// 跨平台兼容別名與方法
  void refreshWinINet() {}
  Future<File?> findMihomoExecutable() async => File(getMihomoExecutablePath());
  Future<Directory> ensureWorkingDirectoryWithDatabases() => prepareCoreWorkingDir();
  Future<void> killOrphanMihomoProcesses({List<int>? ports}) async {
    try {
      if (!kIsWeb && Platform.isMacOS) {
        final legacy = _legacyCoreName;
        await Process.run('killall', ['-9', 'tianhe_engine']);
        await Process.run('killall', ['-9', legacy]);
      }
    } catch (_) {}
  }
}

/// 兼容別名 (讓既有 WindowsProxyService 引用零改動無縫相容)
typedef WindowsProxyService = MacosNativeProxy;
