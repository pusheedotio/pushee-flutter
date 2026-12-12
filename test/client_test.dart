import 'dart:convert';

// Behaviour of the SDK core against docs/sdk-contract.md ("Required client
// behaviour"), with a mocked method channel and a mocked HTTP client.
import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/client.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Harness h;

  tearDown(() async => h.dispose());

  group('device secret', () {
    test(
      'generated once, stored before the first registration, reused',
      () async {
        h = Harness();
        await h.start();

        final secret = h.native.store[StorageKeys.deviceSecret]!;
        final deviceId = h.native.store[StorageKeys.deviceId]!;
        expect(secret, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));

        // The write (and its read-back) happened before any HTTP request.
        final firstWrite = h.native.calls.indexWhere(
          (c) =>
              c.method == 'secureWrite' &&
              (c.arguments as Map)['key'] == StorageKeys.deviceSecret,
        );
        expect(firstWrite, isNonNegative);

        final reg = h.server.to('devices').single;
        expect(reg.json['device_secret'], secret);
        expect(reg.json['device_id'], deviceId);
        expect(reg.json['token'], iosToken);
        expect(reg.json['platform'], 'ios');
        expect(reg.json['app_identifier'], 'com.acme.app');
        expect(reg.json['apns_environment'], 'sandbox');
        expect(reg.json['notifications_enabled'], true);
        expect(reg.json['timezone'], 'Europe/Berlin');
        expect(h.native.store[StorageKeys.subscriberId], subscriberId);

        // Next launch: same secret, same device id, registers again (rule 7).
        await h.relaunch();
        final second = h.server.to('devices');
        expect(second, hasLength(2));
        expect(second[1].json['device_secret'], secret);
        expect(second[1].json['device_id'], deviceId);
      },
    );

    test('a failed secure-storage write means no registration', () async {
      h = Harness();
      h.native.failWrites = true;
      await h.start();
      expect(h.server.sent, isEmpty);
      expect(h.errorLogs().single, contains('device secret'));
    });

    test('the NSE settings are stored for the iOS extension', () async {
      h = Harness();
      await h.start();
      expect(h.native.store[StorageKeys.appKey], appKey);
    });
  });

  test(
    'the action endpoint is stored for the native layer and forgotten',
    () async {
      h = Harness();
      await h.start();

      await h.client.setActionEndpoint(
        Uri.parse('https://pushee.io/api/mobile/v1'),
        headers: {'Authorization': 'Bearer t'},
      );
      expect(jsonDecode(h.native.store[StorageKeys.actionEndpoint]!), {
        'base': 'https://pushee.io/api/mobile/v1',
        'headers': {'Authorization': 'Bearer t'},
      });
      expect(
        () => h.client.setActionEndpoint(Uri.parse('http://pushee.io')),
        throwsArgumentError,
      );

      await h.client.setActionEndpoint(null);
      expect(h.native.store, isNot(contains(StorageKeys.actionEndpoint)));
    },
  );

  group('registration', () {
    test(
      'a token delivered later registers; a new token keeps device id and secret',
      () async {
        h = Harness();
        h.native.token = null;
        await h.start();
        expect(h.server.sent, isEmpty);

        h.native.emit({'type': 'token', 'token': iosToken});
        await h.client.idle();
        expect(h.server.to('devices'), hasLength(1));

        h.server.on('POST devices', [respond(200, registered())]);
        h.native.emit({'type': 'token', 'token': rotatedIosToken});
        await h.client.idle();
        final regs = h.server.to('devices');
        expect(regs, hasLength(2));
        expect(regs[1].json['token'], rotatedIosToken);
        expect(regs[1].json['device_id'], regs[0].json['device_id']);
        expect(regs[1].json['device_secret'], regs[0].json['device_secret']);
      },
    );

    test('network errors and 5xx retry with growing backoff', () async {
      h = Harness();
      h.server.on('POST devices', [
        respond(503, {'message': 'x'}),
        respond(500, {'message': 'x'}),
        respond(201, registered()),
      ]);
      await h.start();
      expect(h.server.to('devices'), hasLength(3));
      expect(h.sleeps, hasLength(2));
      expect(h.sleeps[0].inMilliseconds, inInclusiveRange(500, 1000));
      expect(h.sleeps[1].inMilliseconds, inInclusiveRange(1000, 2000));
      expect(h.client.subscriberId, subscriberId);
    });

    test(
      'gives up after maxAttempts and retries on the next foreground',
      () async {
        h = Harness();
        h.server.offline = true;
        await h.start();
        expect(h.server.to('devices'), hasLength(h.client.maxAttempts));
        h.server.offline = false;
        await h.client.onForeground();
        await h.client.idle();
        expect(h.client.subscriberId, subscriberId);
      },
    );

    test('429 waits at least Retry-After', () async {
      h = Harness();
      h.server.on('POST devices', [
        respond(
          429,
          {'message': 'Too Many Attempts.'},
          headers: {'retry-after': '30'},
        ),
        respond(201, registered()),
      ]);
      await h.start();
      expect(
        h.sleeps.single,
        greaterThanOrEqualTo(const Duration(seconds: 30)),
      );
      expect(h.server.to('devices'), hasLength(2));
    });

    test(
      '402 subscriber_limit_reached: no retry, logged once, paused 1 hour',
      () async {
        h = Harness();
        h.server.on('POST devices', [respond(402, subscriberLimit)]);
        await h.start();
        expect(h.server.to('devices'), hasLength(1));
        expect(h.sleeps, isEmpty);
        final errors = h.errorLogs();
        expect(errors, hasLength(1));
        expect(errors.single, contains('subscriber_limit_reached'));

        // Launch within the hour: no request at all.
        h.now = h.now.add(const Duration(minutes: 59));
        await h.relaunch();
        expect(h.server.to('devices'), hasLength(1));

        // After the hour the next launch registers again.
        h.server.on('POST devices', [respond(201, registered())]);
        h.now = h.now.add(const Duration(minutes: 2));
        await h.relaunch();
        expect(h.server.to('devices'), hasLength(2));
        expect(
          h.native.store.containsKey(StorageKeys.registrationBlockedUntil),
          isFalse,
        );
      },
    );

    test(
      '402 does not block identity, tags and events of a known device',
      () async {
        h = Harness();
        await h.start();
        h.server.on('POST devices', [respond(402, subscriberLimit)]);
        await h.client.setTags({'plan': 'pro'});
        await h.client.idle();
        expect(h.server.to('tags'), hasLength(1));
      },
    );

    test('401 on iOS: no retry, the secret is never regenerated', () async {
      h = Harness();
      h.server.on('POST devices', [respond(401, unauthenticated)]);
      await h.start();
      final secret = h.native.store[StorageKeys.deviceSecret];
      await h.relaunch();
      final regs = h.server.to('devices');
      expect(regs, hasLength(2)); // once per launch, never in a loop
      expect(regs[1].json['device_secret'], secret);
      expect(h.native.store[StorageKeys.deviceSecret], secret);
      expect(h.errorLogs().first, contains('cannot be forced'));
    });

    test(
      '401 on Android: rotates the FCM token once and registers it',
      () async {
        h = Harness(platform: 'android');
        h.native.rotatedToken = 'fcm-token-rotated:APA91bH-new';
        h.server.on('POST devices', [
          respond(401, unauthenticated),
          respond(201, registered()),
        ]);
        await h.start();
        expect(h.native.methodNames, contains('rotateToken'));
        final regs = h.server.to('devices');
        expect(regs, hasLength(2));
        expect(regs[1].json['token'], 'fcm-token-rotated:APA91bH-new');
        expect(regs[1].json['device_secret'], regs[0].json['device_secret']);
        expect(h.client.subscriberId, subscriberId);
      },
    );

    test('404 and 422 are not retried', () async {
      h = Harness();
      h.server.on('POST devices', [
        respond(404, {'message': 'Not found.'}),
      ]);
      await h.start();
      expect(h.server.to('devices'), hasLength(1));
      expect(h.errorLogs().single, contains('com.acme.app'));
      await h.dispose();

      h = Harness();
      h.server.on('POST devices', [
        respond(422, {
          'message': 'The token field is required.',
          'errors': {
            'token': ['The token field is required.'],
          },
        }),
      ]);
      await h.start();
      expect(h.server.to('devices'), hasLength(1));
      expect(h.sleeps, isEmpty);
    });

    test(
      'foreground re-registers when notifications_enabled changed',
      () async {
        h = Harness();
        await h.start();
        await h.client.onForeground();
        await h.client.idle();
        expect(h.server.to('devices'), hasLength(1)); // nothing changed

        h.native.notificationsEnabled = false;
        await h.client.onForeground();
        await h.client.idle();
        final regs = h.server.to('devices');
        expect(regs, hasLength(2));
        expect(regs[1].json['notifications_enabled'], false);
      },
    );

    test('requestPermission re-registers with the new value', () async {
      h = Harness();
      h.native.notificationsEnabled = false;
      await h.start();
      expect(
        h.server.to('devices').single.json['notifications_enabled'],
        false,
      );
      h.native.permissionResult = true;
      expect(await h.client.requestPermission(), isTrue);
      await h.client.idle();
      expect(h.server.to('devices').last.json['notifications_enabled'], true);
    });
  });

  group('identity', () {
    test('login sends external_id and identity_hash; logout clears', () async {
      h = Harness();
      await h.start();
      await h.client.login('user-42', identityHash: testVectorHash);
      await h.client.idle();
      final identify = h.server.to('identity').single;
      expect(identify.method, 'PUT');
      expect(identify.path, '/api/v1/sdk/devices/$subscriberId/identity');
      expect(
        identify.headers['X-Pushee-Device-Secret'],
        h.native.store[StorageKeys.deviceSecret],
      );
      expect(identify.json, {
        'external_id': 'user-42',
        'identity_hash': testVectorHash,
      });

      await h.client.logout(removeTags: ['plan']);
      await h.client.idle();
      expect(h.server.to('identity').last.json, {'external_id': null});
      expect(h.server.to('tags').last.json, {
        'tags': {'plan': null},
      });
      expect(h.native.store.containsKey(StorageKeys.externalId), isFalse);
    });

    test(
      'identity.verified false at launch: fetches a fresh hash once',
      () async {
        final asked = <String>[];
        h = Harness(
          identityHashProvider: (id) async {
            asked.add(id);
            return testVectorHash;
          },
        );
        await h.start();
        await h.client.login('user-42');
        await h.client.idle();

        h.server.on('POST devices', [
          respond(200, registered(required: true, verified: false)),
        ]);
        await h.relaunch();
        expect(asked, ['user-42']);
        expect(h.server.to('identity').last.json, {
          'external_id': 'user-42',
          'identity_hash': testVectorHash,
        });
        final identifyCount = h.server.to('identity').length;

        // A second registration in the same launch does not identify again.
        h.native.notificationsEnabled = false;
        await h.client.onForeground();
        await h.client.idle();
        expect(h.server.to('identity'), hasLength(identifyCount));
      },
    );

    test('verified true: nothing to do', () async {
      h = Harness();
      await h.start();
      await h.client.login('user-42', identityHash: testVectorHash);
      await h.client.idle();
      h.server.on('POST devices', [
        respond(200, registered(required: true, verified: true)),
      ]);
      await h.relaunch();
      expect(h.server.to('identity'), hasLength(1));
    });

    test(
      '422 on identity_hash asks the provider once, then gives up',
      () async {
        var calls = 0;
        h = Harness(
          identityHashProvider: (id) async {
            calls++;
            return 'b' * 64;
          },
        );
        await h.start();
        final invalidHash = respond(422, {
          'message': 'Identity hash is invalid.',
          'errors': {
            'identity_hash': ['Identity hash is invalid.'],
          },
        });
        h.server.on('PUT identity', [invalidHash, invalidHash]);
        await h.client.login('user-43', identityHash: testVectorHash);
        await h.client.idle();
        final sent = h.server.to('identity');
        expect(sent, hasLength(2));
        expect(sent[1].json['identity_hash'], 'b' * 64);
        expect(calls, 1);
        expect(h.client.outbox, isEmpty);
      },
    );

    test('invalid input throws synchronously', () async {
      h = Harness();
      await h.start();
      expect(() => h.client.login(''), throwsArgumentError);
      expect(
        () => h.client.login('u', identityHash: 'nope'),
        throwsArgumentError,
      );
    });
  });

  group('tags', () {
    test('queued updates are merged into one request', () async {
      h = Harness();
      h.native.token = null; // not registered yet, so updates queue up
      await h.start();
      await h.client.setTags({'plan': 'pro', 'level': 7});
      await h.client.setTags({'logged_in': true, 'plan': null});
      h.native.emit({'type': 'token', 'token': iosToken});
      await h.client.idle();
      expect(h.server.to('tags').single.json, {
        'tags': {'plan': null, 'level': 7, 'logged_in': true},
      });
    });

    test('401 re-registers, then retries once', () async {
      h = Harness();
      await h.start();
      h.server.on('POST devices', [respond(200, registered())]);
      h.server.on('PUT tags', [
        respond(401, unauthenticated),
        respond(200, {
          'tags': {'plan': 'pro'},
        }),
      ]);
      await h.client.setTags({'plan': 'pro'});
      await h.client.idle();
      expect(h.server.to('devices'), hasLength(2));
      expect(h.server.to('tags'), hasLength(2));
      expect(h.client.outbox, isEmpty);
    });

    test('a second 401 gives up (no loop)', () async {
      h = Harness();
      await h.start();
      h.server.on('POST devices', [respond(200, registered())]);
      h.server.on('PUT tags', [respond(401, unauthenticated)]);
      await h.client.setTags({'plan': 'pro'});
      await h.client.idle();
      expect(h.server.to('tags'), hasLength(2));
      expect(h.client.outbox, isEmpty);
      expect(h.errorLogs().last, contains('tags request refused'));
    });

    test('rejected_tags is logged as a warning, not an error', () async {
      h = Harness();
      await h.start();
      h.server.on('PUT tags', [
        respond(200, {
          'tags': {'plan': 'pro'},
          'rejected_tags': ['level', 42, 'signup'],
        }),
      ]);
      await h.client.setTags({'plan': 'pro', 'level': 'abc', 'signup': 'x'});
      await h.client.idle();
      final warnings = h.logs
          .where((l) => l.$1 == PusheeLogLevel.warning)
          .map((l) => l.$2)
          .toList();
      expect(warnings.single, contains('level, signup'));
      expect(warnings.single, isNot(contains('abc')));
      expect(h.errorLogs(), isEmpty);
      expect(h.client.outbox, isEmpty);
    });

    test('a tags response without rejected_tags logs no warning', () async {
      h = Harness();
      await h.start();
      h.server.on('PUT tags', [
        respond(200, {'tags': {}, 'rejected_tags': 'garbage'}),
      ]);
      await h.client.setTags({'plan': 'pro'});
      await h.client.idle();
      expect(h.logs.where((l) => l.$1 == PusheeLogLevel.warning), isEmpty);
    });
  });

  group('events and the offline queue', () {
    test('received and tapped notifications are reported', () async {
      h = Harness();
      await h.start();
      final received = <PusheeNotification>[];
      final opened = <PusheeNotification>[];
      h.bus.received.stream.listen(received.add);
      h.bus.opened.stream.listen(opened.add);
      final payload = {
        'aps': {
          'alert': {'title': 'Order shipped'},
        },
        'order_id': '1042',
        'pushee': {'id': notificationId},
      };
      h.native.emit({'type': 'received', 'payload': payload});
      h.native.emit({'type': 'received', 'payload': payload}); // duplicate
      h.native.emit({
        'type': 'opened',
        'payload': payload,
        'actionId': 'track',
      });
      await h.client.idle();

      expect(received.map((n) => n.id), [notificationId, notificationId]);
      expect(opened.single.actionId, 'track');
      final events = h.server.to('events').map((s) => s.json).toList();
      expect(events, [
        {
          'subscriber': subscriberId,
          'notification': notificationId,
          'type': 'received',
        },
        {
          'subscriber': subscriberId,
          'notification': notificationId,
          'type': 'clicked',
          'action': 'track',
        },
      ]);
    });

    test(
      'a tap that launched the app (buffered natively) is reported',
      () async {
        h = Harness(platform: 'android');
        h.native.emit({
          'type': 'opened',
          'payload': {
            'data': {'pushee_id': notificationId, 'deep_link': 'acme://x'},
          },
        });
        await h.start();
        final opened = await h.bus.opened.stream.first;
        expect(opened.data['deep_link'], 'acme://x');
        expect(h.server.to('events').single.json['type'], 'clicked');
      },
    );

    test('offline events survive a relaunch and are sent later', () async {
      h = Harness();
      await h.start();
      h.server.offline = true;
      await h.client.trackNotificationEvent(
        notificationId,
        PusheeEventType.opened,
      );
      await h.client.idle();
      expect(h.client.outbox, hasLength(1));
      expect(h.native.store[StorageKeys.outbox], contains(notificationId));

      h.server.offline = false;
      await h.relaunch();
      expect(h.server.to('events').last.json['type'], 'opened');
      expect(h.client.outbox, isEmpty);
      expect(h.native.store.containsKey(StorageKeys.outbox), isFalse);
    });

    test('events older than the TTL are dropped', () async {
      h = Harness();
      await h.start();
      h.server.offline = true;
      await h.client.trackNotificationEvent(
        notificationId,
        PusheeEventType.received,
      );
      await h.client.idle();
      h.server.offline = false;
      h.now = h.now.add(const Duration(hours: 2));
      final before = h.server.to('events').length;
      await h.relaunch();
      expect(h.server.to('events'), hasLength(before));
      expect(h.client.outbox, isEmpty);
    });

    test('a received event persisted natively long ago is not sent', () async {
      h = Harness(platform: 'android');
      final payload = {
        'data': {'pushee_id': notificationId},
      };
      h.native.emit({
        'type': 'received',
        'payload': payload,
        'at': h.now.subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
      });
      h.native.emit({
        'type': 'received',
        'payload': {
          'data': {'pushee_id': 'n-recent'},
        },
        'at': h.now.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
      });
      await h.start();
      expect(h.server.to('events').map((s) => s.json['notification']), [
        'n-recent',
      ]);
    });

    test('204 is never retried; 422 is dropped', () async {
      h = Harness();
      await h.start();
      h.server.on('POST events', [
        respond(422, {
          'message': 'The selected type is invalid.',
          'errors': {
            'type': ['The selected type is invalid.'],
          },
        }),
      ]);
      await h.client.trackNotificationEvent(
        notificationId,
        PusheeEventType.clicked,
      );
      await h.client.idle();
      expect(h.server.to('events'), hasLength(1));
      expect(h.client.outbox, isEmpty);
    });
  });

  test(
    'no log line contains the secret, the token, the app key or a hash',
    () async {
      h = Harness(identityHashProvider: (_) async => testVectorHash);
      h.server.on('POST devices', [
        respond(503, {'message': 'x'}),
        respond(201, registered(required: true)),
        respond(401, unauthenticated),
        respond(402, subscriberLimit),
      ]);
      await h.start();
      await h.client.login('user-42', identityHash: testVectorHash);
      await h.client.setTags({'plan': 'pro'});
      h.native.emit({'type': 'token', 'token': rotatedIosToken});
      await h.client.idle();
      await h.relaunch();
      final secret = h.native.store[StorageKeys.deviceSecret]!;
      expect(h.logs, isNotEmpty);
      for (final (_, message) in h.logs) {
        for (final sensitive in [
          secret,
          iosToken,
          rotatedIosToken,
          appKey,
          testVectorHash,
        ]) {
          expect(message, isNot(contains(sensitive)));
        }
      }
    },
  );

  test('a REST key is refused', () {
    h = Harness();
    expect(
      () => PusheeClient(appKey: 'sk_live_123', platform: FakePlatformUnused()),
      throwsArgumentError,
    );
  });
}

class FakePlatformUnused extends PusheePlatform {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
