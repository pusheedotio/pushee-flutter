// Consent gate, user-level opt-out, permission status and foreground
// presentation control.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/platform.dart';

import 'support/fakes.dart';

const _iosPayload = {
  'aps': {
    'alert': {'title': 'Live', 'body': 'Already on screen'},
  },
  'flight_id': '42',
  'pushee': {'id': notificationId},
};

/// Secure-storage keys whose values would be sent to the server.
const _sendableKeys = [
  StorageKeys.deviceSecret,
  StorageKeys.deviceId,
  StorageKeys.externalId,
  StorageKeys.identityHash,
  StorageKeys.outbox,
  StorageKeys.subscriberId,
  StorageKeys.appKey,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Harness h;

  tearDown(() async => h.dispose());

  group('consent', () {
    test(
      'nothing is sent or stored before consent; calls are replayed after',
      () async {
        h = Harness(consentRequired: true);
        final client = await h.start();
        await client.login('user-1', identityHash: testVectorHash);
        await client.setTags({'plan': 'pro'});
        await client.setTags({'old': null});
        await client.trackNotificationEvent(
          notificationId,
          PusheeEventType.opened,
        );
        h.native.emit({'type': 'received', 'payload': _iosPayload});
        await client.onForeground();
        await client.idle();

        expect(h.server.sent, isEmpty);
        expect(
          h.native.methodNames,
          isNot(anyOf(contains('initialize'), contains('getToken'))),
        );
        for (final key in _sendableKeys) {
          expect(h.native.store.containsKey(key), isFalse, reason: key);
        }
        expect(client.subscriberId, isNull);

        await client.setConsentGiven(true);
        await client.idle();

        expect(h.native.store[StorageKeys.consentGiven], 'true');
        expect(
          h.server.sent.map((s) => '${s.method} ${s.path.split('/').last}'),
          ['POST devices', 'PUT identity', 'PUT tags'],
        );
        expect(h.server.to('identity').single.json, {
          'external_id': 'user-1',
          'identity_hash': testVectorHash,
        });
        expect(h.server.to('tags').single.json['tags'], {
          'plan': 'pro',
          'old': null,
        });
        // Events from before consent are dropped, not replayed.
        expect(h.server.to('events'), isEmpty);
        expect(h.native.store[StorageKeys.externalId], 'user-1');
      },
    );

    test('the next launch remembers the consent', () async {
      h = Harness(consentRequired: true);
      await (await h.start()).setConsentGiven(true);
      await h.client.idle();
      await h.relaunch();
      expect(h.server.to('devices'), hasLength(2));
    });

    test('a stored refusal keeps the next launch silent', () async {
      h = Harness(consentRequired: true);
      await (await h.start()).setConsentGiven(false);
      await h.relaunch();
      expect(h.server.sent, isEmpty);
      expect(h.native.store[StorageKeys.consentGiven], 'false');
    });

    test('revoking stops every request and keeps the secret; giving it again '
        'resumes as the same device', () async {
      h = Harness(consentRequired: true);
      final client = await h.start();
      await client.setConsentGiven(true);
      await client.idle();
      final before = h.server.sent.length;
      final secret = h.native.store[StorageKeys.deviceSecret];

      await client.setConsentGiven(false);
      await client.setTags({'plan': 'free'});
      await client.trackNotificationEvent(
        notificationId,
        PusheeEventType.opened,
      );
      h.native.notificationsEnabled = false;
      await client.onForeground();
      h.native.emit({'type': 'token', 'token': rotatedIosToken});
      await client.setPushEnabled(false);
      await client.idle();
      expect(h.server.sent, hasLength(before));
      expect(h.native.store[StorageKeys.deviceSecret], secret);

      await client.setConsentGiven(true);
      await client.idle();
      final regs = h.server.to('devices');
      expect(regs.last.json['device_secret'], secret);
      expect(regs.last.json['token'], rotatedIosToken);
      expect(regs.last.json['notifications_enabled'], false);
      expect(h.server.to('tags').single.json['tags'], {'plan': 'free'});
      expect(h.server.to('events'), isEmpty);
    });

    test('taps before consent reach the app but are not reported', () async {
      h = Harness(consentRequired: true);
      final client = await h.start();
      final opened = h.bus.opened.stream.first;
      h.native.emit({'type': 'opened', 'payload': _iosPayload});
      final n = await opened;
      await client.idle();
      // Parsed as APNs although the native layer was not initialised.
      expect(n.id, notificationId);
      expect(n.title, 'Live');
      expect(n.data, {'flight_id': '42'});
      expect(h.server.sent, isEmpty);
    });

    test('without consentRequired, consent is not needed', () async {
      h = Harness();
      final client = await h.start();
      expect(h.server.to('devices'), hasLength(1));
      await client.setConsentGiven(false);
      await client.setTags({'a': 'b'});
      await client.idle();
      expect(h.server.to('tags'), hasLength(1));
    });
  });

  group('push opt-out', () {
    test(
      'pushEnabled false sends notifications_enabled false, persisted',
      () async {
        h = Harness();
        final client = await h.start();
        expect(client.pushEnabled, isTrue);
        expect(h.server.to('devices').last.json['notifications_enabled'], true);

        await client.setPushEnabled(false);
        await client.idle();
        expect(client.pushEnabled, isFalse);
        expect(h.server.to('devices'), hasLength(2));
        expect(
          h.server.to('devices').last.json['notifications_enabled'],
          false,
        );

        // Same value again: no extra registration.
        await client.setPushEnabled(false);
        await client.idle();
        expect(h.server.to('devices'), hasLength(2));

        final relaunched = await h.relaunch();
        expect(relaunched.pushEnabled, isFalse);
        expect(
          h.server.to('devices').last.json['notifications_enabled'],
          false,
        );

        await relaunched.setPushEnabled(true);
        await relaunched.idle();
        expect(h.server.to('devices').last.json['notifications_enabled'], true);
      },
    );

    test('opted in but no OS permission is still false', () async {
      h = Harness();
      h.native.notificationsEnabled = false;
      await h.start();
      expect(h.client.pushEnabled, isTrue);
      expect(h.server.to('devices').last.json['notifications_enabled'], false);
    });

    test(
      'granting permission while opted out does not register again',
      () async {
        h = Harness();
        h.native.notificationsEnabled = false;
        final client = await h.start();
        await client.setPushEnabled(false);
        await client.idle();
        final count = h.server.to('devices').length;
        expect(await client.requestPermission(), isTrue);
        await client.idle();
        expect(h.server.to('devices'), hasLength(count));
      },
    );
  });

  group('permission status', () {
    test('hasPermission reads the state without prompting', () async {
      h = Harness();
      final client = await h.start();
      h.native.notificationsEnabled = false;
      expect(await client.hasPermission(), isFalse);
      h.native.notificationsEnabled = true;
      expect(await client.hasPermission(), isTrue);
      expect(h.native.methodNames, isNot(contains('requestPermission')));
    });
  });

  group('foreground presentation', () {
    Future<Object?> ask() =>
        h.native.callDart('shouldPresent', {'payload': _iosPayload});

    test('shows without a handler', () async {
      h = Harness();
      await h.start();
      expect(await ask(), isTrue);
    });

    test('the handler decides and gets the parsed notification', () async {
      h = Harness();
      await h.start();
      PusheeNotification? seen;
      h.client.presentationHandler = (n) {
        seen = n;
        return n.data['flight_id'] != '42';
      };
      expect(await ask(), isFalse);
      expect(seen?.id, notificationId);
      h.client.presentationHandler = (n) async => true;
      expect(await ask(), isTrue);
    });

    test('shows when the handler throws or times out', () async {
      h = Harness(presentationTimeout: const Duration(milliseconds: 20));
      await h.start();
      h.client.presentationHandler = (_) => throw StateError('boom');
      expect(await ask(), isTrue);
      h.client.presentationHandler = (_) => Completer<bool>().future;
      expect(await ask(), isTrue);
    });

    test('works before consent (local only)', () async {
      h = Harness(consentRequired: true);
      await h.start();
      h.client.presentationHandler = (_) => false;
      expect(await ask(), isFalse);
      expect(h.server.sent, isEmpty);
    });

    test('Android payloads are parsed as FCM messages', () async {
      h = Harness(platform: 'android');
      await h.start();
      PusheeNotification? seen;
      h.client.presentationHandler = (n) {
        seen = n;
        return false;
      };
      expect(
        await h.native.callDart('shouldPresent', {
          'payload': {
            'title': 'Live',
            'data': {'pushee_id': notificationId, 'flight_id': '42'},
          },
        }),
        isFalse,
      );
      expect(seen?.id, notificationId);
      expect(seen?.data, {'flight_id': '42'});
    });

    test('dispose removes the Dart handler (native then shows)', () async {
      h = Harness();
      await h.start();
      h.client.presentationHandler = (_) => false;
      await h.client.dispose();
      expect(await ask(), isNull);
    });
  });

  group('Pushee facade', () {
    late FakeNative native;
    late List<http.Request> requests;

    setUp(() {
      h = Harness(); // only for tearDown
      native = FakeNative()..install();
      requests = [];
    });

    tearDown(() async {
      await Pushee.debugReset();
      native.uninstall();
    });

    test('consentRequired, opt-out and the presentation handler', () async {
      await Pushee.init(
        appKey,
        consentRequired: true,
        platform: MethodChannelPushee(),
        httpClient: MockClient((r) async {
          requests.add(r);
          return r.url.path.endsWith('/devices')
              ? json(201, registered())
              : http.Response('', 204);
        }),
        logLevel: PusheeLogLevel.none,
      );
      await Pushee.login('user-1');
      await Pushee.setPushEnabled(false);
      expect(Pushee.pushEnabled, isFalse);
      expect(await Pushee.hasPermission(), isTrue);
      Pushee.setForegroundPresentationHandler((_) => false);
      expect(
        await native.callDart('shouldPresent', {'payload': _iosPayload}),
        isFalse,
      );
      await Pushee.debugClient!.idle();
      expect(requests, isEmpty);

      await Pushee.setConsentGiven(true);
      await Pushee.debugClient!.idle();
      expect(requests.map((r) => '${r.method} ${r.url.path}'), [
        'POST /api/v1/sdk/devices',
        'PUT /api/v1/sdk/devices/$subscriberId/identity',
      ]);
      expect(requests.first.body, contains('"notifications_enabled":false'));
    });
  });
}
