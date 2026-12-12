// test/v360_enhancements_test.dart

import 'dart:convert';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flclash_v2board_client/business/shop/shop_manager.dart';
import 'package:flclash_v2board_client/core/constants/app_constants.dart';
import 'package:flclash_v2board_client/core/navigation/tianhe_deep_link_guard.dart';
import 'package:flclash_v2board_client/core/network/dio_client.dart';
import 'package:flclash_v2board_client/infrastructure/config/app_config_service.dart';
import 'package:flclash_v2board_client/infrastructure/config/remote_config_model.dart';
import 'package:flclash_v2board_client/infrastructure/core_daemon/core_daemon.dart';
import 'package:flclash_v2board_client/infrastructure/core_daemon/macos_native_proxy.dart';
import 'package:flclash_v2board_client/infrastructure/network/exit_ip_probe_service.dart';

class _StubAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;
  _StubAdapter(this.handler);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);
}

void main() {
  group('v3.6.0 macOS 核心增強單元測試', () {
    test('RemoteCapabilities 解析預設全開與顯式關閉旗標', () {
      const defaults = RemoteCapabilities();
      expect(defaults.resetTraffic, isTrue);
      expect(defaults.couponCheck, isTrue);
      expect(defaults.ticketReply, isTrue);
      expect(defaults.exitIpProbe, isTrue);
      expect(defaults.diagnosticExport, isTrue);

      final parsed = RemoteCapabilities.fromJson({
        'reset_traffic': false,
        'coupon_check': 0,
        'ticket_reply': true,
        'exit_ip_probe': 'false',
        'diagnostic_export': 1,
      });
      expect(parsed.resetTraffic, isFalse);
      expect(parsed.couponCheck, isFalse);
      expect(parsed.ticketReply, isTrue);
      expect(parsed.exitIpProbe, isFalse);
      expect(parsed.diagnosticExport, isTrue);

      final model = RemoteConfigModel.fromJson({
        'api_domain': 'https://api.example.com',
        'latest_version': AppConstants.appVersion,
        'min_version': '3.0.0',
        'capabilities': {'exit_ip_probe': false, 'reset_traffic': true},
      });
      expect(model.capabilities.exitIpProbe, isFalse);
      expect(model.capabilities.resetTraffic, isTrue);
    });

    test('ExitIpProbeService 隱私守則與末段遮蔽格式化', () async {
      const v4 = ExitIpInfo(rawIp: '203.0.113.42', countryCode: 'jp');
      expect(v4.maskedIp, equals('203.0.113.***'));
      expect(v4.formatDisplay(), equals('JP · 203.0.113.***'));
      expect(v4.formatDisplay(reveal: true), equals('JP · 203.0.113.42'));

      const v6 = ExitIpInfo(rawIp: '2001:db8::42', countryCode: 'sg');
      expect(v6.maskedIp, equals('2001:db8::***'));

      var probed = false;
      ExitIpProbeService.instance.debugProbeOverride = () async {
        probed = true;
        return v4;
      };
      addTearDown(() => ExitIpProbeService.instance.debugProbeOverride = null);

      final result = await ExitIpProbeService.instance.probeIfConnected(CoreDaemon.instance);
      expect(result, isNull);
      expect(probed, isFalse, reason: '未連線時絕不可發出對外探測請求');
      expect(ExitIpProbeService.instance.current, isNull);
    });

    test('TianheDeepLinkGuard 白名單與注入攔截', () {
      expect(TianheDeepLinkGuard.parse('tianhe://connect').accepted, isTrue);
      expect(TianheDeepLinkGuard.parse('tianhe://disconnect').accepted, isTrue);
      expect(TianheDeepLinkGuard.parse('tianhe://shop').action, equals(DeepLinkAction.shop));
      expect(TianheDeepLinkGuard.parse('tianhe://ticket').action, equals(DeepLinkAction.ticket));
      expect(TianheDeepLinkGuard.parse('tianhe://diagnostics').action, equals(DeepLinkAction.diagnostics));

      final sw = TianheDeepLinkGuard.parse('tianhe://switch-node?name=HK01');
      expect(sw.accepted, isTrue);
      expect(sw.nodeName, equals('HK01'));

      expect(TianheDeepLinkGuard.parse('https://evil.example/').accepted, isFalse);
      expect(TianheDeepLinkGuard.parse('javascript:alert(1)').accepted, isFalse);
      expect(TianheDeepLinkGuard.parse('tianhe://connect?url=https://evil.example').accepted, isFalse);
      expect(TianheDeepLinkGuard.parse('tianhe://eval').accepted, isFalse);
    });

    test('ShopManager 優惠券折抵計算、核驗與流量重置下單', () async {
      const fixedCoupon = CouponInfo(code: 'MINUS5', type: 1, value: 500);
      expect(fixedCoupon.computeFinalPriceCent(1500), equals(1000));
      expect(fixedCoupon.formatDiscountSummary(1500), contains('¥10.00'));

      const pctCoupon = CouponInfo(code: 'OFF20', type: 2, value: 20);
      expect(pctCoupon.computeFinalPriceCent(1500), equals(1200));

      final capturedPaths = <String>[];
      final capturedBodies = <dynamic>[];
      final dio = Dio(BaseOptions(baseUrl: 'https://test.invalid'));
      dio.httpClientAdapter = _StubAdapter((options) async {
        capturedPaths.add(options.path);
        capturedBodies.add(options.data);
        if (options.path.contains('/coupon/check')) {
          return ResponseBody.fromString(
            jsonEncode({
              'data': {'type': 2, 'value': 25, 'name': 'VIP25'}
            }),
            200,
            headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType]
            },
          );
        }
        return ResponseBody.fromString(
          jsonEncode({'data': 'TRADE_RESET_001'}),
          200,
          headers: {
            Headers.contentTypeHeader: [Headers.jsonContentType]
          },
        );
      });

      final client = DioClient(configService: AppConfigService(), customDio: dio);
      final mgr = ShopManager(dioClient: client);

      final coupon = await mgr.checkCoupon(code: ' VIP25 ', planId: 3);
      expect(coupon.code, equals('VIP25'));
      expect(coupon.type, equals(2));
      expect(coupon.value, equals(25));

      final tradeNo = await mgr.createResetTrafficOrder(planId: 3);
      expect(tradeNo, equals('TRADE_RESET_001'));
      expect(capturedPaths, anyElement(contains('/api/v1/user/coupon/check')));
      expect(capturedPaths, anyElement(contains('/api/v1/user/order/save')));
      expect(capturedBodies.last['period'], equals('reset_price'));
    });

    test('MacosNativeProxy TN2206 外部特權路徑與國內繞過網域', () {
      expect(
        MacosNativeProxy.privilegedTunBinaryPath,
        startsWith('/Library/Application Support/TianheNetwork/'),
      );
      expect(MacosNativeProxy.privilegedTunBinaryPath, isNot(contains('.app')));
      expect(MacosNativeProxy.domesticBypassDomains, contains('*.alipay.com'));
      expect(MacosNativeProxy.domesticBypassDomains, contains('*.12306.cn'));
    });
  });
}
