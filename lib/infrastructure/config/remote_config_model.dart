// lib/infrastructure/config/remote_config_model.dart

import 'dart:convert';
import '../../core/constants/app_constants.dart';

/// 遠端面板能力切換矩陣 (v3.6.0)：防止客戶端向未支援後端端點盲目探測請求
class RemoteCapabilities {
  final bool resetTraffic;
  final bool couponCheck;
  final bool ticketReply;
  final bool exitIpProbe;
  final bool diagnosticExport;

  const RemoteCapabilities({
    this.resetTraffic = true,
    this.couponCheck = true,
    this.ticketReply = true,
    this.exitIpProbe = true,
    this.diagnosticExport = true,
  });

  factory RemoteCapabilities.fromJson(dynamic raw) {
    if (raw is! Map) return const RemoteCapabilities();
    bool p(String k, bool d) {
      final v = raw[k];
      if (v == null) return d;
      if (v is bool) return v;
      if (v is num) return v != 0;
      return v.toString() == '1' || v.toString().toLowerCase() == 'true';
    }

    return RemoteCapabilities(
      resetTraffic: p('reset_traffic', true),
      couponCheck: p('coupon_check', true),
      ticketReply: p('ticket_reply', true),
      exitIpProbe: p('exit_ip_probe', true),
      diagnosticExport: p('diagnostic_export', true),
    );
  }

  Map<String, dynamic> toJson() => {
        'reset_traffic': resetTraffic,
        'coupon_check': couponCheck,
        'ticket_reply': ticketReply,
        'exit_ip_probe': exitIpProbe,
        'diagnostic_export': diagnosticExport,
      };
}

/// 遠端動態配置資料模型
/// 由 AES-256-CBC 解密與 Ed25519 驗簽後還原產生
class RemoteConfigModel {
  final int configRev;
  final String? kid;
  final String apiDomain;
  final List<String> backupApiDomains;
  final String latestVersion;
  final String minVersion;
  final String? manifestUrl;
  final String? apkUrl;
  final List<String> apkUrls;
  final String? exeUrl;
  final List<String> exeUrls;
  final String? dmgUrl;
  final List<String> dmgUrls;
  final String? portableUrl;
  final List<String> portableUrls;
  final String? apkSha256;
  final String? exeSha256;
  final String? dmgSha256;
  final String? portableSha256;
  final String? signature;
  final String? changelog;
  final String? websiteUrl;
  final String? appName;
  final String? customerUrl;
  final String? crispId;
  final String? inviteLink;
  final bool enableNotice;
  final bool enableExchange;
  final bool enableTrafficDetails;
  final bool enableOnlineTicket;
  final List<dynamic> carouselItems;
  final List<dynamic> campusHosts;
  final dynamic bootstrapProxy;
  final RemoteCapabilities capabilities;

  const RemoteConfigModel({
    this.configRev = 0,
    this.kid,
    required this.apiDomain,
    this.backupApiDomains = const [],
    required this.latestVersion,
    required this.minVersion,
    this.manifestUrl,
    this.apkUrl,
    this.apkUrls = const [],
    this.exeUrl,
    this.exeUrls = const [],
    this.dmgUrl,
    this.dmgUrls = const [],
    this.portableUrl,
    this.portableUrls = const [],
    this.apkSha256,
    this.exeSha256,
    this.dmgSha256,
    this.portableSha256,
    this.signature,
    this.changelog,
    this.websiteUrl,
    this.appName,
    this.customerUrl,
    this.crispId,
    this.inviteLink,
    this.enableNotice = true,
    this.enableExchange = false,
    this.enableTrafficDetails = true,
    this.enableOnlineTicket = true,
    this.carouselItems = const [],
    this.campusHosts = const [],
    this.bootstrapProxy,
    this.capabilities = const RemoteCapabilities(),
  });

  /// 取得所有可用 API 網域陣列 (主要網域在前，備用網域在後，自動排除靜態門戶網域)
  List<String> get allApiDomains {
    final list = <String>[];
    void addDomain(String d) {
      var trimmed = d.trim();
      while (trimmed.endsWith('/')) {
        trimmed = trimmed.substring(0, trimmed.length - 1);
      }
      if (trimmed.endsWith('/api/v1')) {
        trimmed = trimmed.substring(0, trimmed.length - 7);
      }
      if (trimmed.isNotEmpty &&
          !list.contains(trimmed) &&
          !trimmed.contains(_portalHost)) {
        list.add(trimmed);
      }
    }

    if (apiDomain.isNotEmpty) {
      addDomain(apiDomain);
    }
    for (final domain in backupApiDomains) {
      addDomain(domain);
    }
    return list;
  }

  List<String> get allApkUrls => _mergeUniqueUrls(apkUrl, apkUrls);
  List<String> get allExeUrls => _mergeUniqueUrls(exeUrl, exeUrls);
  List<String> get allDmgUrls => _mergeUniqueUrls(dmgUrl, dmgUrls);
  List<String> get allPortableUrls =>
      _mergeUniqueUrls(portableUrl, portableUrls);

  static List<String> _mergeUniqueUrls(String? primary, List<String> mirrors) {
    final out = <String>[];
    void addIfValid(String? raw) {
      final t = raw?.trim() ?? '';
      if (t.isNotEmpty && !out.contains(t)) {
        out.add(t);
      }
    }

    addIfValid(primary);
    for (final m in mirrors) {
      addIfValid(m);
    }
    return out;
  }

  /// 從 JSON Map 建構 (相容標準配置與動態路線配置格式)
  factory RemoteConfigModel.fromJson(Map<String, dynamic> json) {
    List<String> parseStringList(dynamic raw) {
      if (raw is List) {
        return raw
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList();
      }
      if (raw is String && raw.trim().isNotEmpty) {
        return [raw.trim()];
      }
      return [];
    }

    final hostSource = json['host_source']?.toString().trim();
    final hosts = parseStringList(json['hosts']);

    String apiDomain = (json['api_domain'] as String?)?.trim() ?? '';
    List<String> backupApiDomains =
        parseStringList(json['backup_api_domains']);

    // hosts 陣列為真實後端 API 節點，host_source 為前台門戶
    if (apiDomain.isEmpty && hosts.isNotEmpty) {
      apiDomain = hosts.first;
      final remainingHosts = hosts.sublist(1);
      for (final h in remainingHosts) {
        if (!backupApiDomains.contains(h)) {
          backupApiDomains.add(h);
        }
      }
    } else if (apiDomain.isEmpty &&
        hostSource != null &&
        hostSource.isNotEmpty) {
      if (!hostSource.contains(_portalHost)) {
        apiDomain = hostSource;
      }
    }

    if (apiDomain.isEmpty) {
      apiDomain = AppConstants.fallbackApiDomains.first;
    }

    while (apiDomain.endsWith('/')) {
      apiDomain = apiDomain.substring(0, apiDomain.length - 1);
    }
    backupApiDomains = backupApiDomains
        .map((h) => h.endsWith('/') ? h.substring(0, h.length - 1) : h)
        .where((h) => !h.contains(_portalHost))
        .toList();

    bool parseBool(dynamic val, bool defaultVal) {
      if (val == null) return defaultVal;
      if (val is bool) return val;
      if (val is num) return val != 0;
      return val.toString() == '1' || val.toString().toLowerCase() == 'true';
    }

    int parseRev(dynamic val) {
      if (val is int) return val;
      if (val is num) return val.toInt();
      return int.tryParse(val?.toString() ?? '') ?? 0;
    }

    final parsedApkUrls = parseStringList(json['apk_urls']);
    final parsedExeUrls = parseStringList(json['exe_urls'] ?? json['win_urls']);
    final parsedDmgUrls = parseStringList(json['dmg_urls'] ?? json['mac_urls']);
    final parsedPortableUrls = parseStringList(json['portable_urls']);

    final rawApkUrl = (json['apk_url'] ?? json['UpdateUrl']) as String?;
    final rawExeUrl = (json['exe_url'] ??
        json['win_url'] ??
        json['windows_url'] ??
        json['exeUrl']) as String?;
    final rawDmgUrl = (json['dmg_url'] ??
        json['mac_url'] ??
        json['macos_url'] ??
        json['dmgUrl']) as String?;
    final rawPortableUrl =
        (json['portable_url'] ?? json['portableUrl']) as String?;

    return RemoteConfigModel(
      configRev: parseRev(json['config_rev']),
      kid: (json['kid'] as String?)?.trim(),
      apiDomain: apiDomain,
      backupApiDomains: backupApiDomains,
      latestVersion: json['latest_version'] as String? ?? '1.0.0',
      minVersion: json['min_version'] as String? ?? '1.0.0',
      manifestUrl: (json['manifest_url'] ?? json['manifestUrl']) as String?,
      apkUrl: rawApkUrl ?? (parsedApkUrls.isNotEmpty ? parsedApkUrls.first : null),
      apkUrls: parsedApkUrls,
      exeUrl: rawExeUrl ?? (parsedExeUrls.isNotEmpty ? parsedExeUrls.first : null),
      exeUrls: parsedExeUrls,
      dmgUrl: rawDmgUrl ?? (parsedDmgUrls.isNotEmpty ? parsedDmgUrls.first : null),
      dmgUrls: parsedDmgUrls,
      portableUrl: rawPortableUrl ??
          (parsedPortableUrls.isNotEmpty ? parsedPortableUrls.first : null),
      portableUrls: parsedPortableUrls,
      apkSha256: (json['apk_sha256'] ?? json['sha256']) as String?,
      exeSha256: json['exe_sha256'] as String?,
      dmgSha256: (json['dmg_sha256'] ?? json['mac_sha256']) as String?,
      portableSha256:
          (json['portable_sha256'] ?? json['portableSha256']) as String?,
      signature: (json['sig'] ?? json['signature']) as String?,
      changelog: json['changelog'] as String?,
      websiteUrl: hostSource ?? (json['website_url'] as String?),
      appName: (json['Authentication'] ?? json['app_name']) as String?,
      customerUrl: (json['Customer'] ?? json['customer_url']) as String?,
      crispId: (json['crisp'] ?? json['crisp_id']) as String?,
      inviteLink: (json['InviteLink'] ?? json['invite_link']) as String?,
      enableNotice: parseBool(json['notice'], true),
      enableExchange: parseBool(json['exchange'], false),
      enableTrafficDetails: parseBool(json['TrafficDetails'], true),
      enableOnlineTicket: parseBool(json['OnlineTicket'], true),
      carouselItems: (json['Carousel'] as List?) ?? const [],
      campusHosts: (json['campusHosts'] as List?) ?? const [],
      bootstrapProxy: json['bootstrap_proxy'] ?? json['bootstrapProxy'],
      capabilities: RemoteCapabilities.fromJson(json['capabilities']),
    );
  }

  /// 合併已通過 Ed25519 驗簽的遠端更新 Manifest (補充多鏡像、SHA-256 與完整更新日誌)
  RemoteConfigModel mergeSignedManifest(RemoteConfigModel manifest) {
    final nextApkUrls = manifest.allApkUrls.isNotEmpty ? manifest.allApkUrls : allApkUrls;
    final nextExeUrls = manifest.allExeUrls.isNotEmpty ? manifest.allExeUrls : allExeUrls;
    final nextDmgUrls = manifest.allDmgUrls.isNotEmpty ? manifest.allDmgUrls : allDmgUrls;
    final nextPortableUrls = manifest.allPortableUrls.isNotEmpty
        ? manifest.allPortableUrls
        : allPortableUrls;

    return RemoteConfigModel(
      configRev: configRev > manifest.configRev ? configRev : manifest.configRev,
      kid: kid ?? manifest.kid,
      apiDomain: apiDomain,
      backupApiDomains: backupApiDomains,
      latestVersion:
          manifest.latestVersion != '1.0.0' ? manifest.latestVersion : latestVersion,
      minVersion: manifest.minVersion != '1.0.0' ? manifest.minVersion : minVersion,
      manifestUrl: manifestUrl ?? manifest.manifestUrl,
      apkUrl: manifest.apkUrl ?? apkUrl ?? (nextApkUrls.isNotEmpty ? nextApkUrls.first : null),
      apkUrls: nextApkUrls,
      exeUrl: manifest.exeUrl ?? exeUrl ?? (nextExeUrls.isNotEmpty ? nextExeUrls.first : null),
      exeUrls: nextExeUrls,
      dmgUrl: manifest.dmgUrl ?? dmgUrl ?? (nextDmgUrls.isNotEmpty ? nextDmgUrls.first : null),
      dmgUrls: nextDmgUrls,
      portableUrl: manifest.portableUrl ??
          portableUrl ??
          (nextPortableUrls.isNotEmpty ? nextPortableUrls.first : null),
      portableUrls: nextPortableUrls,
      apkSha256: manifest.apkSha256 ?? apkSha256,
      exeSha256: manifest.exeSha256 ?? exeSha256,
      dmgSha256: manifest.dmgSha256 ?? dmgSha256,
      portableSha256: manifest.portableSha256 ?? portableSha256,
      signature: signature ?? manifest.signature,
      changelog: (manifest.changelog != null && manifest.changelog!.trim().isNotEmpty)
          ? manifest.changelog
          : changelog,
      websiteUrl: websiteUrl,
      appName: appName,
      customerUrl: customerUrl,
      crispId: crispId,
      inviteLink: inviteLink,
      enableNotice: enableNotice,
      enableExchange: enableExchange,
      enableTrafficDetails: enableTrafficDetails,
      enableOnlineTicket: enableOnlineTicket,
      carouselItems: carouselItems,
      campusHosts: campusHosts,
      bootstrapProxy: bootstrapProxy,
      capabilities: capabilities,
    );
  }

  /// 從 JSON 字串反序列化
  factory RemoteConfigModel.fromRawJson(String str) =>
      RemoteConfigModel.fromJson(json.decode(str) as Map<String, dynamic>);

  /// 序列化為 JSON Map
  Map<String, dynamic> toJson() => {
        'config_rev': configRev,
        if (kid != null) 'kid': kid,
        'api_domain': apiDomain,
        'backup_api_domains': backupApiDomains,
        'latest_version': latestVersion,
        'min_version': minVersion,
        if (manifestUrl != null) 'manifest_url': manifestUrl,
        'apk_url': apkUrl,
        if (apkUrls.isNotEmpty) 'apk_urls': apkUrls,
        'exe_url': exeUrl,
        if (exeUrls.isNotEmpty) 'exe_urls': exeUrls,
        'dmg_url': dmgUrl,
        if (dmgUrls.isNotEmpty) 'dmg_urls': dmgUrls,
        if (portableUrl != null) 'portable_url': portableUrl,
        if (portableUrls.isNotEmpty) 'portable_urls': portableUrls,
        'apk_sha256': apkSha256,
        'exe_sha256': exeSha256,
        'dmg_sha256': dmgSha256,
        if (portableSha256 != null) 'portable_sha256': portableSha256,
        'sig': signature,
        'changelog': changelog,
        'host_source': websiteUrl,
        'website_url': websiteUrl,
        'Authentication': appName,
        'Customer': customerUrl,
        'crisp': crispId,
        'bootstrap_proxy': bootstrapProxy,
        'InviteLink': inviteLink,
        'notice': enableNotice ? 1 : 0,
        'exchange': enableExchange ? 1 : 0,
        'TrafficDetails': enableTrafficDetails ? 1 : 0,
        'OnlineTicket': enableOnlineTicket ? 1 : 0,
        'Carousel': carouselItems,
        'campusHosts': campusHosts,
        'capabilities': capabilities.toJson(),
      };

  /// 序列化為 JSON 字串
  String toRawJson() => json.encode(toJson());

  /// 判定是否有新版本 (以語意化版本號比對，如 3.5.0 > 3.4.0)
  bool hasNewVersion(String currentVersion) {
    return _compareVersions(latestVersion, currentVersion) > 0;
  }

  /// 判定是否為強制更新 (當前版本小於 min_version)
  bool isForceUpdate(String currentVersion) {
    return _compareVersions(currentVersion, minVersion) < 0;
  }

  static int _compareVersions(String v1, String v2) {
    final cleanV1 = v1.replaceAll(RegExp(r'[^0-9.]'), '');
    final cleanV2 = v2.replaceAll(RegExp(r'[^0-9.]'), '');

    final parts1 = cleanV1.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final parts2 = cleanV2.split('.').map((e) => int.tryParse(e) ?? 0).toList();

    final maxLen = parts1.length > parts2.length ? parts1.length : parts2.length;
    for (int i = 0; i < maxLen; i++) {
      final p1 = i < parts1.length ? parts1[i] : 0;
      final p2 = i < parts2.length ? parts2[i] : 0;
      if (p1 > p2) return 1;
      if (p1 < p2) return -1;
    }
    return 0;
  }

  static String get _portalHost => AppConstants.officialWebsiteUrl
      .replaceAll('https://', '')
      .replaceAll('http://', '')
      .replaceAll('/', '');

  /// 兜底靜態配置 (當 DoH 與本機快取均不存在時的緊急降級配置)
  factory RemoteConfigModel.fallback({required List<String> fallbackDomains}) {
    final validDomains =
        fallbackDomains.where((d) => !d.contains(_portalHost)).toList();
    final primary = validDomains.isNotEmpty
        ? validDomains.first
        : (AppConstants.fallbackApiDomains.isNotEmpty
            ? AppConstants.fallbackApiDomains.first
            : '');
    final backups =
        validDomains.length > 1 ? validDomains.sublist(1) : <String>[];
    return RemoteConfigModel(
      apiDomain: primary,
      backupApiDomains: backups,
      websiteUrl: AppConstants.officialWebsiteUrl,
      latestVersion: AppConstants.appVersion,
      minVersion: '1.0.0',
      changelog: '兜底離線預設配置',
    );
  }

  @override
  String toString() {
    return 'RemoteConfigModel(rev: $configRev, latestVersion: $latestVersion, minVersion: $minVersion, routes: ${allApiDomains.length})';
  }
}
