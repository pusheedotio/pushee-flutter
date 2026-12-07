// Verifies the HTTP requests against docs/sdk-contract.md (Endpoints).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pushee/src/api.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/platform.dart';

import 'support/fakes.dart';

/// The "First registration" request of docs/sdk-contract.md, verbatim.
const contractFirstRegistration = '''
{
  "device_secret": "{{device_secret}}",
  "platform": "ios",
  "app_identifier": "com.acme.app",
  "token": "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90",
  "device_id": "3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa",
  "sdk_version": "1.0.0",
  "apns_environment": "sandbox",
  "notifications_enabled": true,
  "timezone": "Europe/Berlin",
  "language": "de-DE",
  "country": "DE"
}''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('registration body', () {
    test('iOS has exactly the fields of the contract example', () {
      final body = PusheeClient.registrationBody(
        deviceSecret: 'k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq',
        info: const PusheePlatformInfo(
          platform: 'ios',
          appIdentifier: 'com.acme.app',
          apnsEnvironment: 'sandbox',
          timezone: 'Europe/Berlin',
          language: 'de-DE',
          country: 'DE',
        ),
        token: iosToken,
        deviceId: '3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa',
        notificationsEnabled: true,
      );
      final contract = (jsonDecode(contractFirstRegistration) as Map)
          .cast<String, Object?>();
      expect(body.keys.toSet(), contract.keys.toSet());
      for (final key in [
        'platform',
        'app_identifier',
        'token',
        'device_id',
        'apns_environment',
        'notifications_enabled',
        'timezone',
        'language',
        'country',
      ]) {
        expect(body[key], contract[key], reason: key);
      }
      expect(body['sdk_version'], matches(RegExp(r'^[0-9A-Za-z.+_-]{1,32}$')));
    });

    test('Android sends no apns_environment', () {
      final body = PusheeClient.registrationBody(
        deviceSecret: 'k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq',
        info: const PusheePlatformInfo(
          platform: 'android',
          appIdentifier: 'com.acme.app',
        ),
        token: androidToken,
        deviceId: '8c1d4e7a-2b3f-4a60-9d51-0e6f7a8b9c10',
        notificationsEnabled: false,
      );
      expect(body.containsKey('apns_environment'), isFalse);
      expect(body['platform'], 'android');
      expect(body['notifications_enabled'], false);
      // Unknown locale data is omitted, not sent as empty strings.
      expect(body.containsKey('timezone'), isFalse);
      expect(body.containsKey('language'), isFalse);
    });

    test('iOS defaults to production when the environment is unknown', () {
      final body = PusheeClient.registrationBody(
        deviceSecret: 'k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq',
        info: const PusheePlatformInfo(platform: 'ios', appIdentifier: 'a.b'),
        token: iosToken,
        deviceId: '3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa',
        notificationsEnabled: true,
      );
      expect(body['apns_environment'], 'production');
    });

    test('sends app_version, os_version and device_model when valid', () {
      final body = PusheeClient.registrationBody(
        deviceSecret: 'k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq',
        info: const PusheePlatformInfo(
          platform: 'ios',
          appIdentifier: 'a.b',
          appVersion: '2.4.1',
          osVersion: '17.4.1',
          deviceModel: 'iPhone15,2',
        ),
        token: iosToken,
        deviceId: '3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa',
        notificationsEnabled: true,
      );
      expect(body['app_version'], '2.4.1');
      expect(body['os_version'], '17.4.1');
      expect(body['device_model'], 'iPhone15,2');

      final android = PusheeClient.registrationBody(
        deviceSecret: 'k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq',
        info: const PusheePlatformInfo(
          platform: 'android',
          appIdentifier: 'a.b',
          appVersion: '1.0.0+42',
          osVersion: '14',
          deviceModel: 'Pixel 8 (Pro)',
        ),
        token: androidToken,
        deviceId: '3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa',
        notificationsEnabled: true,
      );
      expect(android['app_version'], '1.0.0+42');
      expect(android['os_version'], '14');
      expect(android['device_model'], 'Pixel 8 (Pro)');
    });

    test('drops empty or invalid app_version, os_version and device_model', () {
      for (final (app, os, model) in [
        ('', '', ''),
        ('   ', ' ', ' '),
        ('1.0 beta', '17/4', 'Pixel 8™'),
        ('1' * 33, '1' * 33, 'x' * 65),
        ('1.0\n2', 'v1;rm', 'Pixel\n8'),
      ]) {
        final body = PusheeClient.registrationBody(
          deviceSecret: 'k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq',
          info: PusheePlatformInfo(
            platform: 'android',
            appIdentifier: 'a.b',
            appVersion: app,
            osVersion: os,
            deviceModel: model,
          ),
          token: androidToken,
          deviceId: '3f2b8c1e-9a47-4d6e-b1c5-7e0a2d94f8aa',
          notificationsEnabled: true,
        );
        expect(body.containsKey('app_version'), isFalse, reason: app);
        expect(body.containsKey('os_version'), isFalse, reason: os);
        expect(body.containsKey('device_model'), isFalse, reason: model);
      }
    });
  });

  group('requests', () {
    late List<http.Request> requests;
    late PusheeApi api;

    setUp(() {
      requests = [];
      api = PusheeApi(
        appKey: appKey,
        client: MockClient((request) async {
          requests.add(request);
          return http.Response('', 204);
        }),
      );
    });

    void expectJsonHeaders(http.Request r) {
      expect(r.headers['Content-Type'], startsWith('application/json'));
      expect(r.headers['Accept'], 'application/json');
      expect(r.headers['X-Pushee-App-Key'], appKey);
    }

    test(
      'POST /api/v1/sdk/devices: secret in the body, not the header',
      () async {
        await api.register({'device_secret': 'x' * 43, 'platform': 'ios'});
        final r = requests.single;
        expect(r.method, 'POST');
        expect(r.url.toString(), 'https://pushee.io/api/v1/sdk/devices');
        expectJsonHeaders(r);
        expect(r.headers.containsKey('X-Pushee-Device-Secret'), isFalse);
        expect(jsonDecode(r.body), {
          'device_secret': 'x' * 43,
          'platform': 'ios',
        });
      },
    );

    test('PUT identity sends external_id and identity_hash', () async {
      await api.identify(
        subscriberId: subscriberId,
        deviceSecret: 's' * 43,
        externalId: 'user-42',
        identityHash: testVectorHash,
      );
      final r = requests.single;
      expect(r.method, 'PUT');
      expect(r.url.path, '/api/v1/sdk/devices/$subscriberId/identity');
      expectJsonHeaders(r);
      expect(r.headers['X-Pushee-Device-Secret'], 's' * 43);
      expect(jsonDecode(r.body), {
        'external_id': 'user-42',
        'identity_hash': testVectorHash,
      });
    });

    test(
      'PUT identity on logout: the external_id key is present and null',
      () async {
        await api.identify(
          subscriberId: subscriberId,
          deviceSecret: 's' * 43,
          externalId: null,
          identityHash: testVectorHash,
        );
        final body = jsonDecode(requests.single.body) as Map;
        expect(body, {'external_id': null});
        expect(body.containsKey('external_id'), isTrue);
      },
    );

    test('PUT tags wraps the map in "tags"', () async {
      await api.tags(
        subscriberId: subscriberId,
        deviceSecret: 's' * 43,
        tags: {'plan': 'pro', 'logged_in': true, 'level': 7, 'old': null},
      );
      final r = requests.single;
      expect(r.method, 'PUT');
      expect(r.url.path, '/api/v1/sdk/devices/$subscriberId/tags');
      expect(r.headers['X-Pushee-Device-Secret'], 's' * 43);
      expect(jsonDecode(r.body), {
        'tags': {'plan': 'pro', 'logged_in': true, 'level': 7, 'old': null},
      });
    });

    test('POST events: subscriber in the body, action optional', () async {
      await api.event(
        subscriberId: subscriberId,
        deviceSecret: 's' * 43,
        notificationId: notificationId,
        type: 'clicked',
        action: 'track',
      );
      await api.event(
        subscriberId: subscriberId,
        deviceSecret: 's' * 43,
        notificationId: notificationId,
        type: 'received',
      );
      expect(requests[0].url.path, '/api/v1/sdk/events');
      expect(requests[0].headers['X-Pushee-Device-Secret'], 's' * 43);
      expect(jsonDecode(requests[0].body), {
        'subscriber': subscriberId,
        'notification': notificationId,
        'type': 'clicked',
        'action': 'track',
      });
      expect(jsonDecode(requests[1].body), {
        'subscriber': subscriberId,
        'notification': notificationId,
        'type': 'received',
      });
    });

    test('POST ping has no body', () async {
      await api.ping();
      expect(requests.single.url.path, '/api/v1/sdk/ping');
      expect(requests.single.body, isEmpty);
    });
  });

  group('response classification', () {
    ApiResponse classify(
      int status,
      String body, [
      Map<String, String> headers = const {},
    ]) => PusheeApi.classify(http.Response(body, status, headers: headers));

    test('maps every status of the contract table', () {
      expect(classify(201, '{"id":"x"}').outcome, ApiOutcome.success);
      expect(classify(204, '').outcome, ApiOutcome.success);
      expect(
        classify(401, '{"message":"Unauthenticated."}').outcome,
        ApiOutcome.unauthenticated,
      );
      final limit = classify(402, jsonEncode(subscriberLimit));
      expect(limit.outcome, ApiOutcome.subscriberLimitReached);
      expect(limit.describe(), contains('code=subscriber_limit_reached'));
      expect(
        classify(404, '{"message":"Not found."}').outcome,
        ApiOutcome.notFound,
      );
      expect(classify(405, '{"message":"x"}').outcome, ApiOutcome.clientError);
      expect(classify(413, '<html>413</html>').outcome, ApiOutcome.clientError);
      final invalid = classify(
        422,
        '{"message":"m","errors":{"identity_hash":["Identity hash is invalid."]}}',
      );
      expect(invalid.outcome, ApiOutcome.invalid);
      expect(invalid.errorFields, {'identity_hash'});
      final limited = classify(429, '{"message":"Too Many Attempts."}', {
        'retry-after': '30',
      });
      expect(limited.outcome, ApiOutcome.rateLimited);
      expect(limited.retryAfter, const Duration(seconds: 30));
      expect(classify(503, '').outcome, ApiOutcome.server);
    });

    test('network errors are retryable', () async {
      final api = PusheeApi(
        appKey: appKey,
        client: MockClient((_) async => throw http.ClientException('down')),
      );
      final r = await api.ping();
      expect(r.outcome, ApiOutcome.network);
      expect(r.isRetryable, isTrue);
    });
  });

  test('the contract fixture still matches docs/sdk-contract.md', () {
    final doc = File('../../docs/sdk-contract.md');
    if (!doc.existsSync()) {
      markTestSkipped('docs/sdk-contract.md is not in this checkout');
      return;
    }
    expect(doc.readAsStringSync(), contains(contractFirstRegistration.trim()));
  });
}
