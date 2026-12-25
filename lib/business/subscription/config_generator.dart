// lib/business/subscription/config_generator.dart

import 'package:yaml/yaml.dart';
import '../../core/constants/app_constants.dart';
import '../../core/utils/error_sanitizer.dart';
import 'node_model.dart';

/// 路由設定檔生成器
/// 將遠端節點資料整合轉換為符合核心規範之 YAML 設定檔
class ConfigGenerator {
  static final RegExp _whitespaceRegex = RegExp(r'[\x00-\x1F\x7F]+');
  static final RegExp _rawControlCharsRegex = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]+');

  static String _stripRawControlChars(String raw) =>
      raw.replaceAll(_rawControlCharsRegex, '');

  /// 範本 AST 快取：避免每次節點熱切換重新呼叫 `loadYaml` 解析 150KB+ 母體範本 (~200ms -> < 2ms)
  static String? _cachedTemplateSource;
  static Map<String, dynamic>? _cachedTemplateDoc;
  static int _templateParseCount = 0;

  static int get templateParseCountForTesting => _templateParseCount;

  static void resetTemplateCacheForTesting() {
    _cachedTemplateSource = null;
    _cachedTemplateDoc = null;
    _templateParseCount = 0;
  }

  static dynamic _cloneYamlNode(dynamic obj) {
    if (obj is Map) {
      final cloned = <String, dynamic>{};
      obj.forEach((k, v) {
        cloned[k.toString()] = _cloneYamlNode(v);
      });
      return cloned;
    } else if (obj is List) {
      return obj.map(_cloneYamlNode).toList();
    }
    return obj;
  }

  /// 生成標準核心 YAML 字串 (支援動態範本融合 Template Merging)
  /// [singleNodeSlice]: 單節點動態切片 (顯式啟用時僅切片當前選中節點，預設 false 保證全量相容)
  /// [templateYaml]: 下發之原始完整母體骨架 (若提供則 100% 繼承 DNS、策略組與自訂分流規則)
  static String generateYaml({
    required List<NodeModel> nodes,
    required String selectedNodeName,
    String routingMode = 'rule',
    int mixedPort = 7890,
    int controllerPort = 9090,
    String? secret,
    String? controllerSecret,
    bool singleNodeSlice = false,
    String? templateYaml,
  }) {
    if (nodes.isEmpty) {
      throw ArgumentError('節點清單為空，無法生成核心設定檔');
    }

    // 1. 節點重名防護與名稱清理 (防止 Mihomo 解析 duplicate proxy 崩潰)
    final sanitizedNodes = <NodeModel>[];
    final seenNames = <String, int>{};
    for (final n in nodes) {
      String cleanName = n.name.replaceAll(_whitespaceRegex, ' ').trim();
      if (cleanName.isEmpty) cleanName = 'Node';
      String uniqueName = cleanName;
      if (seenNames.containsKey(cleanName)) {
        final count = seenNames[cleanName]! + 1;
        seenNames[cleanName] = count;
        uniqueName = '$cleanName #$count';
      } else {
        seenNames[cleanName] = 1;
      }
      if (uniqueName != n.name) {
        final newRaw = Map<String, dynamic>.from(n.internalRawConfig);
        newRaw['name'] = uniqueName;
        sanitizedNodes.add(NodeModel(
          id: n.id,
          name: uniqueName,
          flagEmoji: n.flagEmoji,
          protocol: n.protocol,
          latencyMs: n.latencyMs,
          rawConfig: newRaw,
        ));
      } else {
        sanitizedNodes.add(n);
      }
    }

    final allSanitizedNames = sanitizedNodes.map((n) => n.name).toList();
    final allSanitizedNamesSet = allSanitizedNames.toSet();
    final targetNode = sanitizedNodes.firstWhere(
      (n) => n.name.trim() == selectedNodeName.trim() || n.id == selectedNodeName,
      orElse: () => sanitizedNodes.first,
    );

    // 若啟用單節點動態切片 (Single-Node Slicing, 防 Root 扒節點)：
    // proxies 僅寫入當前選中之 1 顆節點，其餘未選中節點絕不寫入磁碟！
    final List<NodeModel> effectiveProxies = singleNodeSlice ? [targetNode] : sanitizedNodes;
    final effectiveProxyNames = effectiveProxies.map((n) => n.name).toList();
    final effectiveSelectedName = targetNode.name;

    // 2. 解析後端 templateYaml (若有提供，優先命中靜態 AST 快取以達成 < 2ms 熱切換)
    Map<String, dynamic>? templateDoc;
    if (templateYaml != null && templateYaml.trim().isNotEmpty) {
      if (identical(templateYaml, _cachedTemplateSource) || templateYaml == _cachedTemplateSource) {
        if (_cachedTemplateDoc != null) {
          templateDoc = _cloneYamlNode(_cachedTemplateDoc!) as Map<String, dynamic>;
        }
      } else {
        try {
          _templateParseCount++;
          final loaded = loadYaml(_stripRawControlChars(templateYaml));
          if (loaded is Map) {
            final cleaned = _deepCleanYaml(loaded) as Map<String, dynamic>;
            _cachedTemplateSource = templateYaml;
            _cachedTemplateDoc = cleaned;
            templateDoc = _cloneYamlNode(cleaned) as Map<String, dynamic>;
          }
        } catch (_) {
          SafeLog.d('[ConfigGenerator] 範本 YAML 解析失敗，將使用預設安全範本兜底');
        }
      }
    }

    final buffer = StringBuffer();

    // 3. 基礎設定 (桌面與全平台必備參數覆蓋注入)
    final validMode = ['rule', 'global', 'direct'].contains(routingMode.toLowerCase())
        ? routingMode.toLowerCase()
        : 'rule';

    buffer.writeln('# Tianhe Network Routing Configuration (Dynamic Template Merged)');
    buffer.writeln('mixed-port: $mixedPort');
    buffer.writeln('allow-lan: false');
    buffer.writeln('bind-address: "127.0.0.1"');
    buffer.writeln('mode: $validMode');
    buffer.writeln('log-level: silent'); // 零明文原則：核心日誌靜音
    buffer.writeln('ipv6: false');
    buffer.writeln('tcp-concurrent: true'); // GTM 多 IP 併發競速：自動握手最快健康 IP，0 秒剔除被牆 IP
    buffer.writeln('unified-delay: true'); // 統一代理真實 RTT 延遲測量
    buffer.writeln('external-controller: 127.0.0.1:$controllerPort');
    final effectiveSecret = controllerSecret ?? secret ?? AppConstants.coreSecret;
    buffer.writeln('secret: "$effectiveSecret"');
    buffer.writeln('geo-auto-update: false'); // 防 GitHub 連線更新卡死
    buffer.writeln('geodata-mode: false');
    buffer.writeln('geodata-loader: memconservative');
    buffer.writeln();

    // 4. TUN 虛擬網卡配置 (支持 tun / tun:mixed / tun:gvisor，鎖定 1400 黃金 MTU)
    final lowerMode = routingMode.toLowerCase();
    final bool isTun = lowerMode == 'tun' || lowerMode.startsWith('tun:');
    final String tunStack = lowerMode.endsWith(':gvisor') ? 'gvisor' : 'mixed';
    buffer.writeln('tun:');
    buffer.writeln('  enable: $isTun');
    buffer.writeln('  stack: $tunStack');
    buffer.writeln('  mtu: 1400');
    buffer.writeln('  dns-hijack:');
    buffer.writeln('    - "any:53"');
    buffer.writeln('    - "tcp://any:53"');
    buffer.writeln('  auto-route: true');
    buffer.writeln('  auto-detect-interface: true');
    buffer.writeln();

    // 5. 域名嗅探機制 (Sniffer - 解決 App 寫死純 IP 繞過分流的痛點)
    buffer.writeln('sniffer:');
    buffer.writeln('  enable: true');
    buffer.writeln('  sniff:');
    buffer.writeln('    TLS:');
    buffer.writeln('      ports: [443, 8443]');
    buffer.writeln('    HTTP:');
    buffer.writeln('      ports: [80, 8080-8880]');
    buffer.writeln('  force-domain:');
    buffer.writeln('    - "+.netflix.com"');
    buffer.writeln('    - "+.spotify.com"');
    buffer.writeln('  skip-domain:');
    buffer.writeln('    - "Mijia Cloud"');
    buffer.writeln();

    // 6. DNS 設定 (100% 繼承後端 default-nameserver、proxy-server-nameserver 與 fallback-filter，拔除 "*")
    Map<String, dynamic> finalDns = {};
    if (templateDoc != null && templateDoc['dns'] is Map) {
      finalDns = Map<String, dynamic>.from(templateDoc['dns'] as Map);
    }

    finalDns['enable'] = true;
    finalDns['listen'] = '127.0.0.1:1053';
    finalDns['ipv6'] = false;
    finalDns['enhanced-mode'] = 'fake-ip';
    finalDns['fake-ip-range'] = '198.18.0.1/16';
    finalDns['cache-algorithm'] = 'arc'; // 自適應高效快取算法，即時淘汰過期解析結果

    // 國內手機/桌面系統服務與連通性探測專屬 22 組避讓域名清單 (徹底解決聯通性誤判與 Fake-IP 劫持問題)
    const domesticVendorFilters = [
      '+.market.xiaomi.com',
      'weatherapi.market.xiaomi.com',
      '+.hicloud.com',
      '+.vmall.com',
      'connectivitycheck.platform.hicloud.com',
      '+.heytapmobile.com',
      '+.oppo.com',
      '+.coloros.com',
      '+.vivoglobal.com',
      '+.vivo.com',
      '+.meizu.com',
      '*.lan',
      '+.local',
      '+.msftconnecttest.com',
      '+.msftncsi.com',
      'connectivitycheck.gstatic.com',
      'time.*.com',
      'ntp.*.com',
      '+.stun.*',
      'localhost.ptlogin2.qq.com',
      '+.srv.nintendo.net',
      '+.stun.playstation.net',
    ];

    // 清洗 fake-ip-filter (徹底移除 "*" 避免 Fake-IP 全面失效，並融合 22 組廠商避讓白名單)
    final Set<String> mergedFakeIpFilters = {};
    if (finalDns['fake-ip-filter'] is List) {
      for (final item in (finalDns['fake-ip-filter'] as List)) {
        final s = item.toString().trim();
        if (s.isNotEmpty && s != '*') {
          mergedFakeIpFilters.add(s);
        }
      }
    }
    mergedFakeIpFilters.addAll(domesticVendorFilters);
    finalDns['fake-ip-filter'] = mergedFakeIpFilters.toList();

    // 自動修補頂格誤寫之 fallback-filter
    if (finalDns['fallback-filter'] == null &&
        templateDoc != null &&
        templateDoc['fallback-filter'] is Map) {
      finalDns['fallback-filter'] = Map<String, dynamic>.from(templateDoc['fallback-filter'] as Map);
    }

    // 確保關鍵 DNS 伺服器配置存在 (防節點伺服器域名解析死鎖)
    if (finalDns['default-nameserver'] == null || (finalDns['default-nameserver'] as List).isEmpty) {
      finalDns['default-nameserver'] = ['223.5.5.5', '119.29.29.29', '114.114.114.114'];
    }
    if (finalDns['proxy-server-nameserver'] == null || (finalDns['proxy-server-nameserver'] as List).isEmpty) {
      finalDns['proxy-server-nameserver'] = ['223.5.5.5', '119.29.29.29', '114.114.114.114'];
    }
    if (finalDns['nameserver'] == null || (finalDns['nameserver'] as List).isEmpty) {
      finalDns['nameserver'] = ['223.5.5.5', '119.29.29.29', '114.114.114.114'];
    }
    if (finalDns['fallback'] == null || (finalDns['fallback'] as List).isEmpty) {
      finalDns['fallback'] = [
        AppConstants.cloudflareDnsOverHttpsFallback,
        AppConstants.googleDnsOverHttpsFallback,
        AppConstants.tencentDnsOverHttpsFallback,
        AppConstants.aliDnsOverHttpsFallback,
      ];
    }
    if (finalDns['fallback-filter'] == null) {
      finalDns['fallback-filter'] = {
        'geoip': true,
        'geoip-code': 'CN',
        'geosite': ['gfw'],
        'ipcidr': ['240.0.0.0/4'],
        'domain': ['+.google.com'],
      };
    }

    buffer.writeln('dns:');
    _writeYamlMap(buffer, finalDns, 2);
    buffer.writeln();

    // 7. 節點定義 (proxies - 單節點動態切片落地)
    buffer.writeln('proxies:');
    for (final node in effectiveProxies) {
      final config = Map<String, dynamic>.from(node.internalRawConfig);
      config['name'] = node.name;

      // ANYTLS / VLESS / Trojan 協定相容性消毒
      final protoLower = (config['type'] ?? node.protocol).toString().toLowerCase();
      config['type'] = protoLower;

      if (protoLower == 'anytls') {
        if (!config.containsKey('password') && config.containsKey('uuid')) {
          config['password'] = config['uuid'];
        }
        if (!config.containsKey('uuid') && config.containsKey('password')) {
          config['uuid'] = config['password'];
        }
      } else if (protoLower == 'vless') {
        if (!config.containsKey('uuid') && config.containsKey('password')) {
          config['uuid'] = config['password'];
        }
        if (!config.containsKey('network')) {
          config['network'] = 'tcp';
        }
      }

      // 布林值欄位強型別化 (避免被 quote 轉為字串引發 Mihomo YAML 解析異常)
      for (final boolKey in ['tls', 'udp', 'skip-cert-verify', 'xudp']) {
        if (config.containsKey(boolKey)) {
          final val = config[boolKey];
          if (val is String) {
            config[boolKey] = (val.toLowerCase() == 'true' || val == '1');
          } else if (val is num) {
            config[boolKey] = (val == 1);
          }
        }
      }

      // 數值欄位強型別化
      if (config.containsKey('port')) {
        final p = int.tryParse(config['port'].toString());
        if (p != null) config['port'] = p;
      }
      if (config.containsKey('alterId')) {
        final a = int.tryParse(config['alterId'].toString());
        if (a != null) config['alterId'] = a;
      }

      buffer.writeln('  - name: "${_escape(node.name)}"');
      config.forEach((k, v) {
        if (k == 'name' || v == null) return;
        if (v is Map) {
          buffer.writeln('    $k:');
          _writeYamlMap(buffer, v, 6);
        } else if (v is List) {
          buffer.writeln('    $k:');
          _writeYamlList(buffer, v, 6);
        } else if (v is String) {
          if (_shouldQuote(v)) {
            buffer.writeln('    $k: "${_escape(v)}"');
          } else {
            buffer.writeln('    $k: $v');
          }
        } else {
          buffer.writeln('    $k: $v');
        }
      });
    }
    buffer.writeln();

    // 8. 策略群組 (proxy-groups - 融合後端範本並清洗懸空節點，防 proxy not found 崩潰)
    final List<Map<String, dynamic>> finalProxyGroups = [];
    const specialKeywords = {'DIRECT', 'REJECT', 'PASS', 'COMPATIBLE', 'GLOBAL'};

    if (templateDoc != null && templateDoc['proxy-groups'] is List) {
      final rawGroups = (templateDoc['proxy-groups'] as List)
          .whereType<Map>()
          .map((m) => Map<String, dynamic>.from(m))
          .toList();
      final validGroupNames = rawGroups
          .map((g) => g['name']?.toString() ?? '')
          .where((s) => s.isNotEmpty)
          .toSet();

      for (final rawGroup in rawGroups) {
        final groupName = rawGroup['name']?.toString() ?? '';
        if (groupName.isEmpty) continue;

        final groupMap = Map<String, dynamic>.from(rawGroup);
        final originalProxies = (groupMap['proxies'] as List?) ?? [];
        final newProxies = <String>{};

        for (final entry in originalProxies) {
          final str = entry.toString().trim();
          if (str.isEmpty) continue;

          // 若為其他策略組或特殊關鍵字，保留！
          if (validGroupNames.contains(str) || specialKeywords.contains(str.toUpperCase())) {
            newProxies.add(str);
          } else {
            // 若為具體伺服器節點名稱
            if (singleNodeSlice) {
              // 單節點切片：其餘 25 顆節點收斂替換為當前選中節點，杜絕 proxy not found！
              newProxies.add(effectiveSelectedName);
            } else {
              // 全量模式：在全量清單中則保留，若不在則替換為選中節點 (O(1) Set 查詢防萬級節點退化)
              if (allSanitizedNamesSet.contains(str)) {
                newProxies.add(str);
              } else {
                newProxies.add(effectiveSelectedName);
              }
            }
          }
        }

        // 防呆保底：若策略組為空，塞入選中節點
        if (newProxies.isEmpty) {
          newProxies.add(effectiveSelectedName);
        }

        final list = newProxies.toList();
        // 核心加固：確保選中節點始終排在策略組第 0 位 (優先於 DIRECT 等保底項)，杜絕默認選中 DIRECT 導致走直連出海被牆！
        if (list.contains(effectiveSelectedName)) {
          list.remove(effectiveSelectedName);
          list.insert(0, effectiveSelectedName);
        }

        groupMap['proxies'] = list;
        finalProxyGroups.add(groupMap);
      }
    }

    // 確保存在 PROXY 策略組
    if (!finalProxyGroups.any((g) => g['name'] == 'PROXY')) {
      finalProxyGroups.insert(0, {
        'name': 'PROXY',
        'type': 'select',
        'proxies': [
          effectiveSelectedName,
          if (!singleNodeSlice) ...effectiveProxyNames.where((n) => n != effectiveSelectedName),
          'DIRECT',
        ],
      });
    } else {
      // 確保 PROXY 策略組首位為有效選中節點
      final proxyGroup = finalProxyGroups.firstWhere((g) => g['name'] == 'PROXY');
      final list = (proxyGroup['proxies'] as List?)?.map((e) => e.toString()).toList() ?? [];
      list.remove(effectiveSelectedName);
      list.insert(0, effectiveSelectedName);
      proxyGroup['proxies'] = list;
    }

    // 確保存在 GLOBAL 策略組 (滿足 global 模式切換，首位直連選中節點)
    if (!finalProxyGroups.any((g) => g['name'] == 'GLOBAL')) {
      finalProxyGroups.insert(1, {
        'name': 'GLOBAL',
        'type': 'select',
        'proxies': [
          effectiveSelectedName,
          'PROXY',
          if (!singleNodeSlice) ...effectiveProxyNames.where((n) => n != effectiveSelectedName),
          'DIRECT',
        ],
      });
    } else {
      final globalGroup = finalProxyGroups.firstWhere((g) => g['name'] == 'GLOBAL');
      final list = (globalGroup['proxies'] as List?)?.map((e) => e.toString()).toList() ?? [];
      list.remove(effectiveSelectedName);
      list.insert(0, effectiveSelectedName);
      globalGroup['proxies'] = list;
    }

    buffer.writeln('proxy-groups:');
    for (final group in finalProxyGroups) {
      buffer.writeln('  - name: "${_escape(group['name'].toString())}"');
      group.forEach((k, v) {
        if (k == 'name' || v == null) return;
        if (v is Map) {
          buffer.writeln('    $k:');
          _writeYamlMap(buffer, v, 6);
        } else if (v is List) {
          buffer.writeln('    $k:');
          _writeYamlList(buffer, v, 6);
        } else if (v is String) {
          if (_shouldQuote(v)) {
            buffer.writeln('    $k: "${_escape(v)}"');
          } else {
            buffer.writeln('    $k: $v');
          }
        } else {
          buffer.writeln('    $k: $v');
        }
      });
    }
    buffer.writeln();

    // 9. 規則提供者 (rule-providers - 100% 完整繼承後端範本)
    if (templateDoc != null && templateDoc['rule-providers'] is Map) {
      buffer.writeln('rule-providers:');
      _writeYamlMap(buffer, templateDoc['rule-providers'] as Map, 2);
      buffer.writeln();
    }

    // 10. 分流規則集 (rules - 100% 完整繼承後端自訂 rules，無則使用高水準保底)
    List<String> finalRules = [];
    if (templateDoc != null && templateDoc['rules'] is List) {
      finalRules = (templateDoc['rules'] as List)
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }
    if (finalRules.isEmpty) {
      // 升級後的優質保底規則 (優先以 GEOSITE 分流海外域名，杜絕 GEOIP 觸發海外域名實時 DNS 解析逾時)
      finalRules = [
        'DOMAIN-SUFFIX,local,DIRECT',
        'IP-CIDR,127.0.0.0/8,DIRECT',
        'IP-CIDR,172.16.0.0/12,DIRECT',
        'IP-CIDR,192.168.0.0/16,DIRECT',
        'IP-CIDR,10.0.0.0/8,DIRECT',
        'GEOSITE,gfw,PROXY',
        'GEOSITE,geolocation-!cn,PROXY',
        'GEOIP,CN,DIRECT',
        'MATCH,PROXY',
      ];
    }

    buffer.writeln('rules:');
    for (final r in finalRules) {
      buffer.writeln('  - $r');
    }

    return buffer.toString();
  }

  /// 遞迴深度清理 YamlMap 與 YamlList，轉換為可修改之 Dart 原生 Map 與 List
  static dynamic _deepCleanYaml(dynamic yamlObject) {
    if (yamlObject is YamlMap || yamlObject is Map) {
      final map = <String, dynamic>{};
      yamlObject.forEach((k, v) {
        map[k.toString()] = _deepCleanYaml(v);
      });
      return map;
    } else if (yamlObject is YamlList || yamlObject is List) {
      return yamlObject.map((e) => _deepCleanYaml(e)).toList();
    }
    return yamlObject;
  }

  static void _writeYamlMap(StringBuffer buffer, Map map, int indent) {
    final pad = ' ' * indent;
    map.forEach((key, value) {
      if (value == null) return;
      if (value is Map) {
        buffer.writeln('$pad$key:');
        _writeYamlMap(buffer, value, indent + 2);
      } else if (value is List) {
        buffer.writeln('$pad$key:');
        _writeYamlList(buffer, value, indent + 2);
      } else if (value is String) {
        if (_shouldQuote(value)) {
          buffer.writeln('$pad$key: "${_escape(value)}"');
        } else {
          buffer.writeln('$pad$key: $value');
        }
      } else {
        buffer.writeln('$pad$key: $value');
      }
    });
  }

  static void _writeYamlList(StringBuffer buffer, List list, int indent) {
    final pad = ' ' * indent;
    for (final item in list) {
      if (item is Map) {
        buffer.writeln('$pad-');
        _writeYamlMap(buffer, item, indent + 2);
      } else if (item is String) {
        if (_shouldQuote(item)) {
          buffer.writeln('$pad- "${_escape(item)}"');
        } else {
          buffer.writeln('$pad- $item');
        }
      } else {
        buffer.writeln('$pad- $item');
      }
    }
  }

  static bool _shouldQuote(String str) {
    if (str.isEmpty) return true;
    if (str == 'true' || str == 'false' || str == 'null' || str == 'yes' || str == 'no') return true;
    const specialChars = [':', '{', '}', '[', ']', ',', '&', '*', '#', '?', '|', '-', '<', '>', '=', '!', '%', '@', '\\', '"', '\''];
    if (specialChars.any((c) => str.contains(c)) || str.startsWith(' ') || str.endsWith(' ')) {
      return true;
    }
    for (int i = 0; i < str.length; i++) {
      final code = str.codeUnitAt(i);
      if (code < 0x20 || code == 0x7F) return true;
    }
    return false;
  }

  static String _escape(String str) {
    return str
        .replaceAll(_rawControlCharsRegex, '')
        .replaceAll('\\', '\\\\')
        .replaceAll('"', '\\"')
        .replaceAll('\r', '\\r')
        .replaceAll('\n', '\\n')
        .replaceAll('\t', '\\t');
  }

  /// 從傳入的 Clash/Mihomo YAML 字串中解析出節點清單 (具備髒資料過濾與重名消毒)
  static List<NodeModel> parseProxiesFromYaml(String yamlContent) {
    try {
      final sanitizedRaw = _stripRawControlChars(yamlContent);
      final doc = loadYaml(sanitizedRaw);
      if (doc is! Map || doc['proxies'] is! List) {
        return [];
      }

      final proxiesList = doc['proxies'] as List;
      final result = <NodeModel>[];
      final seenNames = <String, int>{};

      for (int i = 0; i < proxiesList.length; i++) {
        final item = proxiesList[i];
        if (item is Map) {
          final map = Map<String, dynamic>.from(item);

          // 1. 驗證是否為有效代理節點 (過濾無效 server/port/type 與公告卡片)
          if (!_isValidProxyMap(map)) continue;

          // 2. 清理名稱中異常控制字元
          String rawName = (map['name']?.toString() ?? 'Node').replaceAll(_whitespaceRegex, ' ').trim();
          if (rawName.isEmpty) rawName = 'Node_${i + 1}';

          // 3. 重名節點防護：為同名節點自動追加唯一後綴，避免核心衝突
          String uniqueName = rawName;
          if (seenNames.containsKey(rawName)) {
            final count = seenNames[rawName]! + 1;
            seenNames[rawName] = count;
            uniqueName = '$rawName #$count';
          } else {
            seenNames[rawName] = 1;
          }

          map['name'] = uniqueName;
          result.add(NodeModel.fromProxyMap(map, id: 'node_$i', sanitizedName: uniqueName));
        }
      }

      return result;
    } catch (_) {
      SafeLog.d('[ConfigGenerator] YAML 解析失敗');
      return [];
    }
  }

  /// 檢查節點欄位是否具備連線基礎，並剔除非代理之公告卡片
  static bool _isValidProxyMap(Map map) {
    final server = map['server']?.toString().trim();
    if (server == null || server.isEmpty) return false;

    final portVal = map['port'];
    if (portVal == null) return false;
    final port = int.tryParse(portVal.toString());
    if (port == null || port <= 0 || port > 65535) return false;

    final type = map['type']?.toString().trim().toLowerCase();
    if (type == null || type.isEmpty || type == 'unknown') return false;

    // 過濾機場常見之純通知/到期提示卡片
    final name = map['name']?.toString() ?? '';
    const announcementKeywords = ['到期', '剩餘', '剩余', '流量', '官网', '官網', '通知', 'TG群', '公告', '频道', '頻道'];
    for (final kw in announcementKeywords) {
      if (name.contains(kw)) return false;
    }

    return true;
  }
}
