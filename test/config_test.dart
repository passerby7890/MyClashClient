// test/config_test.dart

import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flclash_v2board_client/core/crypto/aes_decryptor.dart';
import 'package:flclash_v2board_client/infrastructure/config/remote_config_model.dart';
import 'package:flclash_v2board_client/infrastructure/config/doh_resolver.dart';
import 'package:flclash_v2board_client/infrastructure/config/app_config_service.dart';

void main() {
  group('階段一：動態配置與 AES 解密 + Ed25519 驗簽單元測試', () {
    const rawConfigJson = '''
    {
      "api_domain": "https://api.v2board-test.com",
      "backup_api_domains": ["https://backup1.v2board-test.com", "https://backup2.v2board-test.com"],
      "latest_version": "2.1.0",
      "min_version": "1.5.0",
      "apk_url": "https://dl.test.com/app.apk",
      "exe_url": "https://dl.test.com/app.exe",
      "changelog": "修復節點自動同步問題"
    }
    ''';

    // 以 k1 私鑰簽署並經 AES-256-CBC 加密之合法遠端配置 (config_rev = 10)
    const signedConfigCipherV10 =
        'UYMZoRMGQ6U8jODd+81xurzbqgY0OLF1IVOBRB0uz16CUnk1JtE1mqblVm6Vn5bM'
        '7TUCcsC+lzZC1v6x271mZA/NhrlSUQQ1SQHdVrLYXEie+xV73m4wcQWJ1HjKZNU8'
        'D3LsCw7dnMVZQZGo3iTFAaT/X8F/uYcif2oPFO1lc5lk0B9/H6iM6qAV5L1Coq/N'
        's0MRYqjlk4Ffb9u7yQ4Rf2umKcwEzFYFZnIo20raMLb8Sa+SiW70XnPnzI1alvfg'
        'ar4Sv5wL1rwuWFX0Szqy1DRQJR8nEQ7Qm2VKakhMDRpa3zsqOSs4t/fuu2qKe2PZ'
        '+icTWnHYzZ9oCjqJZ0WaRTj3D8LfhDTcVwTOTG6m8Scv0jfy3QCeVkHgedmhNbES'
        'bO9SwuvqmRc9B3H27GbufS94gZJCfXJK/DJCxGiwzLEnfNBI5AuijtW4eR9Gn1Ea'
        'ZfRVJ6okEcSH3B00JKgOiJgR7cbdPMlQtzXSpXj6W3J7h8Kf5ZNwZrbd1Wqg97DK'
        'sCfmgQow+YWZG5z2KCzb7FxxCRAnLtMugYs/cx3Ut7djJLqir4fxQTKSWxi2UvOT'
        'vG6mWMPAbqETmDfoqpVBVA==';

    test('1. AES-256-CBC 加解密驗證 (包含帶引號的 TXT 字串清理)', () {
      final decryptor = AesDecryptor();

      final encryptedBase64 = decryptor.encrypt(rawConfigJson);
      expect(encryptedBase64.isNotEmpty, isTrue);

      final dnsWrappedTxt = '"$encryptedBase64"';
      final decrypted = decryptor.decrypt(dnsWrappedTxt);
      final jsonMap = json.decode(decrypted) as Map<String, dynamic>;

      expect(jsonMap['api_domain'], equals('https://api.v2board-test.com'));
      expect(jsonMap['latest_version'], equals('2.1.0'));
      expect(jsonMap['min_version'], equals('1.5.0'));
    });

    test('2. RemoteConfigModel 版本比對邏輯測試', () {
      final model = RemoteConfigModel.fromRawJson(rawConfigJson);

      expect(model.hasNewVersion('1.0.0'), isTrue);
      expect(model.hasNewVersion('2.1.0'), isFalse);
      expect(model.hasNewVersion('2.2.0'), isFalse);

      expect(model.isForceUpdate('1.2.0'), isTrue);
      expect(model.isForceUpdate('1.5.0'), isFalse);
    });

    test('3. DohResolver 模擬 Cloudflare DoH 解析', () async {
      final mockCipher = AesDecryptor.encryptDefault(rawConfigJson);

      final mockClient = MockClient((request) async {
        if (request.url.host == 'cloudflare-dns.com') {
          return http.Response(
            json.encode({
              'Status': 0,
              'Answer': [
                {'name': 'config.test.com', 'type': 16, 'data': '"$mockCipher"'}
              ]
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('Not Found', 404);
      });

      final resolver = DohResolver(client: mockClient);
      final resultTxt = await resolver.resolveTxtMultiLevel('config.test.com');

      expect(resultTxt, contains(mockCipher));
    });

    test('4. AppConfigService 端到端 AES 解密與 Ed25519 驗簽還原測試', () async {
      final mockClient = MockClient((request) async {
        return http.Response(
          json.encode({
            'Status': 0,
            'Answer': [
              {'name': 'config.test.com', 'type': 16, 'data': '"$signedConfigCipherV10"'}
            ]
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final resolver = DohResolver(client: mockClient);
      final service = AppConfigService(dohResolver: resolver);

      final config = await service.fetchRemoteConfig();
      expect(config.configRev, equals(10));
      expect(config.apiDomain, equals('https://api.v2board-test.com'));
      expect(config.allApiDomains.length, equals(3));
    });

    test('5. 嚴格封死無加密/無簽章 Base64 降級漏洞', () async {
      const unsignedTianheJson = '''
      {
        "Authentication": "天河网络",
        "host_source": "https://portal.thjs789.com/",
        "hosts": [
          "https://8.218.176.238:3389"
        ]
      }
      ''';

      final base64Txt = base64.encode(utf8.encode(unsignedTianheJson));
      final mockClient = MockClient((request) async {
        return http.Response(
          json.encode({
            'Status': 0,
            'Answer': [
              {'name': 'novaclash.spsr86.cv', 'type': 16, 'data': '"$base64Txt"'}
            ]
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final resolver = DohResolver(client: mockClient);
      final service = AppConfigService(dohResolver: resolver);

      expect(
        () => service.fetchRemoteConfig(),
        throwsA(isA<FormatException>()),
      );
    });

    test('6. 驗證 hosts 優先代入 API，門戶前台 portal 絕對隔離', () {
      final config = RemoteConfigModel.fromJson({
        'Authentication': '天河网络',
        'host_source': 'https://portal.thjs789.com/',
        'hosts': [
          'https://8.218.176.238:3389',
          'https://8.218.176.238:8443',
          'https://8.219.196.216:3389'
        ]
      });

      expect(config.apiDomain, equals('https://8.218.176.238:3389'));
      expect(config.websiteUrl, equals('https://portal.thjs789.com/'));
      expect(config.backupApiDomains, contains('https://8.218.176.238:8443'));
      expect(config.allApiDomains.contains('https://portal.thjs789.com'), isFalse);
    });

    test('7. 驗證多段分割 TXT (k2 簽章 + AES-256-CBC) 正確組裝驗簽還原', () async {
      const multiChunkSignedTxt =
          '"Ze6Em6rN+K+Ng7yYIlK4UoZOe+Rs25WogAYwGFvV/EgndNtQGgFfCytxXXusDRLmnQn/Of5pif+ZRsnTMTUS/mkB+EpXE3XEh/YME4YUVe3hKTvNe6MGnat3R8Mic2y5zB7M0ruEZYaGeOnvaDyxpbT9B6u52OQXV6YBlqbJLuaV6HWAFzAdjQkCAXz3xpJWK4UPDrG7FvRHnmN3qGel0qbacvw82nOxRK27irdhzoT9bM+og1hUshGfkb" '
          '"+e5ADSLKddTr6GpcH52tBQOh43ra7rFEg6AENfaLS3mY9WRHewqyCuPgarQUDQ2LQNNeID3l9tdgcTKs16iAqQ7iLjyzmPYqriRzdXfvdO4zArBe52DJUWNn0v2emcljfkHFcU17x0Hgqdj4sWEUsIYX6aGjB3FL49NCvX6HnPDrnIzxECI37mrO2REcK9sT3JeVF9xu0+LEWSN7yMK6XXMJLpnvIB7/C4cEJflGXBqYNdv5+SZ2J37U+Z" '
          '"Vmiz092bSMpPQt0xsDxqpKzXGKcSw7uIDQhiSu+kW6TEKcapPdU4DaxG1z9hihV07wewqCF9M7Cqrp56gdcmBTSQgofVaMTiRh4giFf13ieJlT/G27CUsOX8iJ3JDQDJkjnB31yL9EEqctAwVXcWHqCnr7na8ItOsG10GRYAutyCsYo1vOLkntKMIQkerg98y6BORjKTd29mnI7BZSdfjy8jNQryvaApthbNRKLdlfubwGb3NJzmrpcaAG" '
          '"2S1aNQyP5j8azQ902k5SuL/snXeiJHJC53hWgU6mOqxGIRYvVZvK2AfbLnGQ7jP6ki4UfQN/KSz90EiAMT6pjcw8a2nkjPio77QiRa+okTbqZpAFEB4wtKG73dlrXS2BVK3oASC57NDQ7l+97wLEv0RUcoM7QIyGkZsabP/ecI6oJN6HKRpByBsBelzPqItFxXLivLnTKeK7PH+e9Y"';

      final mockClient = MockClient((request) async {
        return http.Response(
          json.encode({
            'Status': 0,
            'Answer': [
              {
                'name': 'thjsqaes32.spsr86.cv',
                'type': 16,
                'data': multiChunkSignedTxt,
              }
            ]
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final resolver = DohResolver(client: mockClient);
      final service = AppConfigService(dohResolver: resolver);

      final config = await service.fetchRemoteConfig();
      expect(config.configRev, equals(150));
      expect(config.kid, equals('k2'));
      expect(config.appName, equals('天河网络'));
      expect(config.apiDomain, equals('https://8.218.176.238:3389'));
      expect(config.backupApiDomains, contains('https://8.218.176.238:8443'));
      expect(config.backupApiDomains, contains('https://8.219.196.216:3389'));
      expect(config.websiteUrl, equals('https://portal.thjs789.com/'));
      expect(config.customerUrl, equals('https://t.me/q8891qcom'));
      expect(config.crispId, equals('b8b32705-d834-41b5-b6f5-6849fa0679d6'));
      expect(config.inviteLink, equals('https://0n21.com/#/register?code='));
      expect(config.latestVersion, equals('1.0.0'));
      expect(config.minVersion, equals('1.0.0'));
      expect(config.apkUrl, equals('https://portal.thjs789.com/d/android.apk'));
      expect(config.enableTrafficDetails, isTrue);
      expect(config.enableOnlineTicket, isTrue);
      expect(config.enableNotice, isTrue);
      expect(config.carouselItems.length, equals(1));
    });

    test('8. 實戰驗證 AES-256-CBC 密文還原與模型解析', () {
      final decryptor = AesDecryptor();
      const ossCiphertext =
          'a+QP/3qULxpZwhueNjcxwKJ6soturvOaDOH7r94u7G3sD6MIKVUkeIyndS7pW4o+/LM3VmDqF8So4Mn2kWNeHmPPoRklVQC9LnlccHjXHeBOUcxNeUv8huJucLpUMQqGW/KJ3/m/uaJOea2pz9gnqJ9Xm9jq7K9wGAg421qUDLAZLxQVVI52oDM+7O68U5PnMwpaCryzOx/AU/f2yyAU5X9zI/CuM5b4HRp61iI2j5FRS9l05H9uaebGi+PH7HJLZ1mckor+/FXih2oLuAwqaqlWwNhL3FNPE5fS61o0dLy7J1lvGWOnCgu8haq/87ZM+CY4Zv/Jy1gF5/mT7QR1ZfmQqfo/VlgBiDp4oqOH/okpY/jkywV6pZOjUY19xlqtNBsXLBEsJnlK4pXRUOPBodixQ/k1ggXYX8GPkxhoFyzCq0HaiNjQRO0H9NuHmPrOKJ5oYWKBKaeRvk6eLccCo1+0pBWlIJ5iP3Oz7lhnxUzX5E/r7PRGyKKD3sjg4y6G1r4u5VV9Ye3cAbMYoBafrq8SjSFR5lZUsdVTnBVhUgAC0LCszKeVCSWq8nyd8rYi41bcntZpESlNJftsZ+T/uT50PRnPILkrc70QiBJ8cWthxyhEk2P+PTEggolXB+5S5U8xMz5MgzN4ejhQUFPX6Rg9fpgmJ7+EQJQw7aOGyfxlanSc7lDPQ9vykDkNEKBimUnxk3XEBK78iOfyJHg/SoL+DZr3iRpm/fxB09tJtZ4MwZwoSG1uzp4YURFkde9IG+7W1z+qDKxNJDFrGLWow7ItAThPLHH9+nyxYKR8WM7JJRoGkVyVLNaYW5wHKAgE+zTSxbPEcSK9N5urZMuU1LvzoOji6F40911/bhdM9M6aUTdXIOKSBsrEBKQe6XDE';

      final decrypted = decryptor.decrypt(ossCiphertext);
      final jsonMap = json.decode(decrypted) as Map<String, dynamic>;
      final config = RemoteConfigModel.fromJson(jsonMap);

      expect(config.appName, equals('天河网络'));
      expect(config.apiDomain, equals('https://8.218.176.238:3389'));
      expect(config.backupApiDomains, contains('https://8.218.176.238:8443'));
    });

    test('9. 境內 DoH 第一梯隊並行競速驗證 (含單端點故障隔離)', () async {
      const mockCipher = 'cipher_tencent_aliyun_race_win';

      final mockClient = MockClient((request) async {
        final host = request.url.host;
        if (host == 'doh.pub' || host == '223.5.5.5') {
          return http.Response(
            json.encode({
              'Status': 0,
              'Answer': [
                {'name': 'novaclash.spsr86.cv', 'type': 16, 'data': '"$mockCipher"'}
              ]
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response('Timeout or Error', 503);
      });

      final resolver = DohResolver(client: mockClient);
      final txt = await resolver.resolveTxtMultiLevel('novaclash.spsr86.cv');
      expect(txt, contains(mockCipher));
    });
  });
}
