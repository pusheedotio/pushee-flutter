// iOS Live Activities: argument passing, validation, the queue and the
// Android refusal, with a mocked method channel and a mocked HTTP client.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/outbox.dart';
import 'package:pushee/src/platform.dart';

import 'support/fakes.dart';

const activityToken = '80a1b2c3d4e5f60718293a4b5c6d7e8f';
const pushToStartToken = 'ffeeddccbbaa99887766554433221100ffee';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Harness h;

  tearDown(() async => h.dispose());

  group('requests', () {
    test('enter and exit hit the live-activities endpoint', () async {
      h = Harness();
      await h.start();
      await h.client.enterLiveActivity(
        'order:42',
        'DeliveryAttributes',
        activityToken.toUpperCase(),
      );
      await h.client.idle();
      await h.client.exitLiveActivity('order:42');
      await h.client.idle();

      final sent = h.server.to('live-activities');
      expect(sent, hasLength(2));
      expect(sent[0].method, 'PUT');
      expect(
        sent[0].path,
        '/api/v1/sdk/devices/$subscriberId/live-activities/order%3A42',
      );
      expect(sent[0].json, {
        'activity_type': 'DeliveryAttributes',
        'token': activityToken,
      });
      expect(
        sent[0].headers['X-Pushee-Device-Secret'],
        h.native.store[StorageKeys.deviceSecret],
      );
      expect(sent[1].method, 'DELETE');
      expect(sent[1].path, sent[0].path);
      expect(sent[1].body, isNull);
      expect(h.client.outbox, isEmpty);
    });

    test('push-to-start set and remove', () async {
      h = Harness();
      await h.start();
      await h.client.setPushToStartToken(
        'DeliveryAttributes',
        pushToStartToken,
      );
      await h.client.idle();
      await h.client.removePushToStartToken('DeliveryAttributes');
      await h.client.idle();

      final sent = h.server.to('push-to-start');
      expect(sent.map((s) => s.method), ['PUT', 'DELETE']);
      expect(
        sent[0].path,
        '/api/v1/sdk/devices/$subscriberId/live-activity-types/'
        'DeliveryAttributes/push-to-start',
      );
      expect(sent[0].json, {'token': pushToStartToken});
      expect(sent[1].body, isNull);
    });

    test(
      'queued while unregistered; only the latest change per id is sent',
      () async {
        h = Harness();
        h.native.token = null;
        await h.start();
        await h.client.enterLiveActivity('a1', 'T', activityToken);
        await h.client.exitLiveActivity('a1');
        await h.client.enterLiveActivity('a2', 'T', activityToken);
        expect(h.client.outbox.map((o) => o.kind), [
          OutboxKind.liveActivity,
          OutboxKind.liveActivity,
        ]);

        h.native.emit({'type': 'token', 'token': iosToken});
        await h.client.idle();
        expect(
          h.server.to('live-activities').map((s) => '${s.method} ${s.path}'),
          [
            'DELETE /api/v1/sdk/devices/$subscriberId/live-activities/a1',
            'PUT /api/v1/sdk/devices/$subscriberId/live-activities/a2',
          ],
        );
      },
    );

    test('5xx is retried, 422 is dropped', () async {
      h = Harness();
      await h.start();
      h.server.on('PUT live-activities', [
        respond(503, {'message': 'x'}),
        respond(422, {
          'message': 'x',
          'errors': {
            'token': ['x'],
          },
        }),
      ]);
      await h.client.enterLiveActivity('a1', 'T', activityToken);
      await h.client.idle();
      expect(h.server.to('live-activities'), hasLength(2));
      expect(h.client.outbox, isEmpty);
      expect(h.errorLogs().last, contains('liveActivity request refused'));
    });

    test('tokens never appear in logs', () async {
      h = Harness();
      await h.start();
      await h.client.enterLiveActivity('a1', 'T', activityToken);
      await h.client.setPushToStartToken('T', pushToStartToken);
      await h.client.idle();
      for (final (_, message) in h.logs) {
        expect(message, isNot(contains(activityToken)));
        expect(message, isNot(contains(pushToStartToken)));
      }
    });
  });

  group('validation', () {
    test(
      'invalid ids, types and tokens throw before anything is queued',
      () async {
        h = Harness();
        await h.start();
        final c = h.client;
        expect(
          () => c.enterLiveActivity('', 'T', activityToken),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a' * 129, 'T', activityToken),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a b', 'T', activityToken),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a1', '1Type', activityToken),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a1', 'My-Type', activityToken),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a1', 'T', 'abc'),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a1', 'T', 'zz$activityToken'),
          throwsArgumentError,
        );
        expect(
          () => c.enterLiveActivity('a1', 'T', 'a' * 401),
          throwsArgumentError,
        );
        expect(() => c.exitLiveActivity('a/b'), throwsArgumentError);
        expect(
          () => c.setPushToStartToken('', pushToStartToken),
          throwsArgumentError,
        );
        expect(() => c.setPushToStartToken('T', 'xyz'), throwsArgumentError);
        expect(() => c.removePushToStartToken('a b'), throwsArgumentError);
        expect(c.outbox, isEmpty);

        // The edges are accepted.
        await c.enterLiveActivity('A.b_c:d-1${'x' * 119}', '_T.x9', 'a' * 400);
        await c.setPushToStartToken('T', 'a' * 16);
        await c.idle();
        expect(h.server.to('live-activities'), hasLength(1));
        expect(h.server.to('push-to-start'), hasLength(1));
      },
    );

    test('an invalid token is not echoed in the error', () {
      h = Harness();
      expect(
        () => h.build().enterLiveActivity('a1', 'T', 'secret-not-hex'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            isNot(contains('secret')),
          ),
        ),
      );
    });
  });

  group('setupDefaultLiveActivities', () {
    test('iOS: calls the native method', () async {
      h = Harness();
      await h.start();
      await h.client.setupDefaultLiveActivities();
      expect(h.native.methodNames, contains('setupDefaultLiveActivities'));
    });

    test('native events register, end and set push-to-start tokens', () async {
      h = Harness();
      await h.start();
      h.native.emit({
        'type': 'pushToStartToken',
        'activityType': 'PusheeLiveActivityAttributes',
        'token': pushToStartToken,
      });
      h.native.emit({
        'type': 'liveActivityToken',
        'activityId': 'order-7',
        'activityType': 'PusheeLiveActivityAttributes',
        'token': activityToken,
      });
      await h.client.idle();
      h.native.emit({'type': 'liveActivityEnded', 'activityId': 'order-7'});
      // A malformed event is ignored.
      h.native.emit({'type': 'liveActivityToken', 'activityId': 'x'});
      await h.client.idle();

      expect(h.server.to('push-to-start').single.json, {
        'token': pushToStartToken,
      });
      final la = h.server.to('live-activities');
      expect(la.map((s) => s.method), ['PUT', 'DELETE']);
      expect(la[0].json, {
        'activity_type': 'PusheeLiveActivityAttributes',
        'token': activityToken,
      });
    });

    test(
      'native unsupported_platform (old iOS) maps to the exception',
      () async {
        h = Harness();
        await h.start();
        h.native.uninstall();
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(MethodChannelPushee.methodChannel, (
          call,
        ) async {
          throw PlatformException(
            code: 'unsupported_platform',
            message: 'needs iOS 17.2',
          );
        });
        expect(
          h.client.setupDefaultLiveActivities(),
          throwsA(
            isA<PusheeUnsupportedPlatformException>().having(
              (e) => e.message,
              'message',
              'needs iOS 17.2',
            ),
          ),
        );
      },
    );
  });

  group('Android', () {
    test(
      'every Live Activity call throws PusheeUnsupportedPlatformException',
      () async {
        h = Harness(platform: 'android');
        await h.start();
        final c = h.client;
        final unsupported = throwsA(
          isA<PusheeUnsupportedPlatformException>().having(
            (e) => e.message,
            'message',
            'Live Activities are only available on iOS',
          ),
        );
        expect(
          () => c.enterLiveActivity('a1', 'T', activityToken),
          unsupported,
        );
        expect(() => c.exitLiveActivity('a1'), unsupported);
        expect(() => c.setPushToStartToken('T', activityToken), unsupported);
        expect(() => c.removePushToStartToken('T'), unsupported);
        expect(() => c.setupDefaultLiveActivities(), unsupported);
        expect(
          h.native.methodNames,
          isNot(contains('setupDefaultLiveActivities')),
        );
        expect(c.outbox, isEmpty);
      },
    );

    test('the native Android layer answers unsupported_platform', () async {
      h = Harness(platform: 'android');
      h.build();
      expect(
        MethodChannelPushee().setupDefaultLiveActivities(),
        throwsA(isA<PusheeUnsupportedPlatformException>()),
      );
    });
  });

  group('consent', () {
    test('calls before consent are replayed once it is given', () async {
      // Before consent the native layer is not initialised; the Flutter
      // target platform decides.
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      h = Harness(consentRequired: true);
      await h.start();
      await h.client.enterLiveActivity('a1', 'T', activityToken);
      expect(h.server.sent, isEmpty);
      await h.client.setConsentGiven(true);
      await h.client.idle();
      expect(h.server.to('live-activities'), hasLength(1));
    });
  });

  group('Pushee facade', () {
    late FakeNative native;

    setUp(() => native = FakeNative()..install());

    tearDown(() async {
      await Pushee.debugReset();
      native.uninstall();
    });

    test('forwards to the client', () async {
      h = Harness(); // disposed by the outer tearDown
      final server = FakeServer();
      await Pushee.init(
        appKey,
        platform: MethodChannelPushee(),
        httpClient: server.client,
        logLevel: PusheeLogLevel.none,
      );
      await Pushee.debugClient!.idle();
      expect(
        () => Pushee.enterLiveActivity('a1', 'T', 'nope'),
        throwsArgumentError,
      );
      await Pushee.enterLiveActivity('a1', 'T', activityToken);
      await Pushee.setPushToStartToken('T', activityToken);
      await Pushee.debugClient!.idle();
      await Pushee.exitLiveActivity('a1');
      await Pushee.removePushToStartToken('T');
      await Pushee.setupDefaultLiveActivities();
      await Pushee.debugClient!.idle();
      expect(server.to('live-activities').map((s) => s.method), [
        'PUT',
        'DELETE',
      ]);
      expect(server.to('push-to-start').map((s) => s.method), [
        'PUT',
        'DELETE',
      ]);
      expect(native.methodNames, contains('setupDefaultLiveActivities'));
    });
  });
}
