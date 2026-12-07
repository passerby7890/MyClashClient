import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import '../constants/app_constants.dart';
import '../utils/error_sanitizer.dart';
import 'tls_policy.dart';
import '../../infrastructure/config/app_config_service.dart';

/// 安全 HTTP 客戶端 (基於 Dio 封裝)
/// 支援動態 BaseUrl 切換、統一逾時設定、全域 Headers 與容錯備援
class DioClient {
  final AppConfigService _configService;
  late final Dio _dio;

  DioClient({
    required AppConfigService configService,
    Dio? customDio,
    List<Interceptor>? interceptors,
  }) : _configService = configService {
    if (customDio != null) {
      _dio = customDio;
    } else {
      final osLabel = !kIsWeb && Platform.isMacOS ? 'macOS' : 'Windows';
      _dio = Dio(
        BaseOptions(
          baseUrl: _configService.currentApiDomain,
          connectTimeout: const Duration(milliseconds: AppConstants.connectTimeoutMs),
          receiveTimeout: const Duration(milliseconds: AppConstants.receiveTimeoutMs),
          sendTimeout: const Duration(milliseconds: AppConstants.connectTimeoutMs),
          headers: {
            'Accept': 'application/json',
            'Content-Type': 'application/json; charset=UTF-8',
            'User-Agent': 'TianheNetwork/${AppConstants.appVersion} ($osLabel)',
          },
          responseType: ResponseType.json,
        ),
      );

      if (!kIsWeb) {
        _dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () {
            final client = HttpClient();
            // 🛡️ 絕招一：禁止系統 HTTP 代理 (強制 DIRECT 直連，無視系統代理 / Fiddler / Charles 抓包)
            client.findProxy = (uri) => 'DIRECT';
            client.badCertificateCallback =
                (X509Certificate cert, String host, int port) => TlsPolicy.isIpLiteralHost(host);
            return client;
          },
        );
      }
    }

    // 注入動態 BaseUrl、時鐘偏移偵測與 force_direct 直連攔截器
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          if (!options.path.startsWith('http')) {
            var base = _configService.currentApiDomain.trim();
            while (base.endsWith('/')) {
              base = base.substring(0, base.length - 1);
            }
            if (base.endsWith('/api/v1')) {
              base = base.substring(0, base.length - 7);
            }
            options.baseUrl = base;
          }
          if (options.extra['force_direct'] == true && _useRescueProxy && !kIsWeb) {
            try {
              final directResp = await _getDirectDio().fetch(options);
              _configService.recordServerDateHeader(directResp.headers.value('date'));
              return handler.resolve(directResp);
            } on DioException catch (e) {
              _configService.recordServerDateHeader(e.response?.headers.value('date'));
              return handler.reject(e, true);
            } catch (_) {}
          }
          return handler.next(options);
        },
        onResponse: (response, handler) {
          _configService.recordServerDateHeader(response.headers.value('date'));
          return handler.next(response);
        },
        onError: (DioException err, handler) async {
          _configService.recordServerDateHeader(err.response?.headers.value('date'));
          final statusCode = err.response?.statusCode;
          final isFailoverError = err.type == DioExceptionType.connectionTimeout ||
              err.type == DioExceptionType.connectionError ||
              err.type == DioExceptionType.receiveTimeout ||
              err.type == DioExceptionType.sendTimeout ||
              err.type == DioExceptionType.badCertificate ||
              statusCode == 404 ||
              (statusCode != null && statusCode >= 500 && statusCode <= 524);

          final allDomains = _configService.availableApiDomains;
          final retryCount = (err.requestOptions.extra['api_failover_retry'] as int?) ?? 0;

          if (isFailoverError && retryCount < allDomains.length && allDomains.length > 1) {
            final nextDomain = _configService.switchNextApiDomain();
            SafeLog.d('[DioClient] 遭遇連線異常 (code: $statusCode, type: ${err.type})，自動切換備援線路重試 (${retryCount + 1}/${allDomains.length})');

            final options = err.requestOptions;
            options.extra['api_failover_retry'] = retryCount + 1;

            var base = nextDomain.trim();
            while (base.endsWith('/')) {
              base = base.substring(0, base.length - 1);
            }
            if (base.endsWith('/api/v1')) {
              base = base.substring(0, base.length - 7);
            }
            options.baseUrl = base;

            // ⚡ 強制替換絕對網址的 Host 與 Port（根除 baseUrl 被 Dio 忽略的 Bug！）
            if (options.path.startsWith('http://') || options.path.startsWith('https://')) {
              try {
                final oldUri = Uri.parse(options.path);
                final newBaseUri = Uri.parse(base);
                final replacedUri = oldUri.replace(
                  scheme: newBaseUri.scheme,
                  host: newBaseUri.host,
                  port: newBaseUri.hasPort ? newBaseUri.port : (newBaseUri.scheme == 'https' ? 443 : 80),
                );
                options.path = replacedUri.toString();
              } catch (_) {}
            }

            try {
              final response = await _dio.fetch(options);
              return handler.resolve(response);
            } on DioException catch (retryErr) {
              return handler.next(retryErr);
            } catch (retryErr) {
              return handler.next(
                DioException(
                  requestOptions: options,
                  error: retryErr,
                ),
              );
            }
          }

          return handler.next(err);
        },
      ),
    );

    if (interceptors != null) {
      _dio.interceptors.addAll(interceptors);
    }
  }

  /// 取得全域動態配置服務
  AppConfigService get configService => _configService;

  /// 取得底層 Dio 實例
  Dio get dio => _dio;

  /// 新增攔截器 (如 AuthInterceptor) - 插入於直連分發層之前，確保 force_direct 請求仍帶完整憑證 Header
  void addInterceptor(Interceptor interceptor) {
    final insertIdx = _dio.interceptors.isNotEmpty ? _dio.interceptors.length - 1 : 0;
    _dio.interceptors.insert(insertIdx, interceptor);
  }

  Dio? _directBypassDio;
  Dio _getDirectDio() {
    if (_directBypassDio != null) return _directBypassDio!;
    final direct = Dio(
      BaseOptions(
        baseUrl: _configService.currentApiDomain,
        connectTimeout: _dio.options.connectTimeout,
        receiveTimeout: _dio.options.receiveTimeout,
        sendTimeout: _dio.options.sendTimeout,
        headers: Map<String, dynamic>.from(_dio.options.headers),
        responseType: ResponseType.json,
      ),
    );
    if (!kIsWeb) {
      direct.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient();
          client.findProxy = (uri) => 'DIRECT';
          client.badCertificateCallback =
              (X509Certificate cert, String host, int port) => TlsPolicy.isIpLiteralHost(host);
          return client;
        },
      );
    }
    _directBypassDio = direct;
    return direct;
  }

  bool _useRescueProxy = false;
  bool get useRescueProxy => _useRescueProxy;

  /// 設定是否啟用緊急前置代理 (PROXY 127.0.0.1:7890)
  void setRescueProxyMode(bool enable) {
    if (kIsWeb || _useRescueProxy == enable) return;
    _useRescueProxy = enable;
    _dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.badCertificateCallback =
            (X509Certificate cert, String host, int port) => TlsPolicy.isIpLiteralHost(host);
        if (enable) {
          client.findProxy = (uri) => 'PROXY 127.0.0.1:7890';
        } else {
          client.findProxy = (uri) => 'DIRECT';
        }
        return client;
      },
    );
    SafeLog.d('[DioClient] 網路通道模式已切換: ${enable ? "RESCUE_PROXY" : "DIRECT"}');
  }

  /// 手動輪替至下一個備援 API 網域
  String rotateHost() {
    return _configService.switchNextApiDomain();
  }

  /// 通用 GET 請求
  Future<Response<T>> get<T>(
    String path, {
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    return _dio.get<T>(
      path,
      queryParameters: queryParameters,
      options: options,
      cancelToken: cancelToken,
    );
  }

  /// 通用 POST 請求
  Future<Response<T>> post<T>(
    String path, {
    dynamic data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
  }) async {
    return _dio.post<T>(
      path,
      data: data,
      queryParameters: queryParameters,
      options: options,
      cancelToken: cancelToken,
    );
  }
}
