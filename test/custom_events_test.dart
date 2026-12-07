// Custom events (`POST /api/v1/sdk/devices/{id}/events`): validation,
// batching, the offline queue and notification attribution.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/api.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/outbox.dart';
import 'package:pushee/src/platform.dart';
import 'package:pushee/src/validation.dart';

import 'support/fakes.dart';

const _iosPayload = {
  'aps': {
    'alert': {'title': 'Sale'},
  },
  'pushee': {'id': notificationId},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('validation', () {
    Matcher throwsArg = throwsA(isA<ArgumentError>());

    test('name: 1 to 64 characters from [A-Za-z0-9_.:-], case sensitive', () {
      expect(validateCustomEvent('purchase'), {'name': 'purchase'});
      expect(validateCustomEvent('Level_Up.v2:done-1'), {
        'name': 'Level_Up.v2:done-1',
      });
      expect(validateCustomEvent('a' * 64)['name'], 'a' * 64);
      expect(() => validateCustomEvent(''), throwsArg);
      expect(() => validateCustomEvent('a' * 65), throwsArg);
      expect(() => validateCustomEvent('add to cart'), throwsArg);
      expect(() => validateCustomEvent('kauf/ä'), throwsArg);
    });

    test('names starting with pushee_ (any case) are reserved', () {
      expect(() => validateCustomEvent('pushee_open'), throwsArg);
      expect(() => validateCustomEvent('PUSHEE_open'), throwsArg);
      expect(() => validateCustomEvent('Pushee_Open'), throwsArg);
      expect(validateCustomEvent('pusheeopen')['name'], 'pusheeopen');
      expect(validateCustomEvent('my_pushee_open')['name'], 'my_pushee_open');
    });

    test('properties: at most 20 flat keys with scalar values', () {
      final twenty = {for (var i = 0; i < 20; i++) 'k$i': i};
      expect(
        validateCustomEvent('e', properties: twenty)['properties'],
        twenty,
      );
      expect(
        () => validateCustomEvent('e', properties: {...twenty, 'k20': 1}),
        throwsArg,
      );

      final ok = validateCustomEvent(
        'purchase',
        properties: {
          'sku': 'A-1',
          'price': 9.99,
          'qty': 2,
          'gift': false,
          'coupon': null,
          'note': 'x' * 256,
        },
      );
      expect(ok['properties'], {
        'sku': 'A-1',
        'price': 9.99,
        'qty': 2,
        'gift': false,
        'coupon': null,
        'note': 'x' * 256,
      });

      expect(
        () => validateCustomEvent('e', properties: {'note': 'x' * 257}),
        throwsArg,
      );
      expect(
        () => validateCustomEvent(
          'e',
          properties: {
            'nested': {'a': 1},
          },
        ),
        throwsArg,
      );
      expect(
        () => validateCustomEvent(
          'e',
          properties: {
            'list': [1, 2],
          },
        ),
        throwsArg,
      );
      expect(
        () => validateCustomEvent('e', properties: {'bad key': 1}),
        throwsArg,
      );
      expect(() => validateCustomEvent('e', properties: {'': 1}), throwsArg);
      expect(
        () => validateCustomEvent('e', properties: {'k' * 65: 1}),
        throwsArg,
      );
      expect(
        () => validateCustomEvent('e', properties: {'n': double.nan}),
        throwsArg,
      );
    });

    test('an empty properties map is left out', () {
      expect(validateCustomEvent('e', properties: {}), {'name': 'e'});
    });

    test('value: finite, absolute value at most 1e9', () {
      expect(validateCustomEvent('e', value: 9.99)['value'], 9.99);
      expect(validateCustomEvent('e', value: 1000000000)['value'], 1000000000);
      expect(validateCustomEvent('e', value: -1e9)['value'], -1e9);
      expect(validateCustomEvent('e', value: 0)['value'], 0);
      expect(() => validateCustomEvent('e', value: 1000000001), throwsArg);
      expect(() => validateCustomEvent('e', value: -1e9 - 0.5), throwsArg);
      expect(() => validateCustomEvent('e', value: double.nan), throwsArg);
      expect(() => validateCustomEvent('e', value: double.infinity), throwsArg);
    });
  });

  group('client', () {
    late Harness h;

    tearDown(() async => h.dispose());

    test('an invalid event throws and is never queued or sent', () async {
      h = Harness();
      await h.start();
      await expectLater(h.client.trackEvent('pushee_x'), throwsArgumentError);
      await expectLater(
        h.client.trackEvent(
          'ok',
          properties: {for (var i = 0; i < 21; i++) 'k$i': i},
        ),
        throwsArgumentError,
      );
      await expectLater(
        h.client.trackEvent(
          'ok',
          properties: {
            'a': {'b': 1},
          },
        ),
        throwsArgumentError,
      );
      await expectLater(
        h.client.trackEvent('ok', value: 2e9),
        throwsArgumentError,
      );
      await h.client.idle();
      expect(h.client.outbox, isEmpty);
      expect(h.server.to('customEvents'), isEmpty);
    });

    test('request: path, headers and body', () async {
      h = Harness();
      await h.start();
      await h.client.trackEvent(
        'purchase',
        properties: {'sku': 'A-1', 'price': 9.99, 'gift': false},
        value: 9.99,
      );
      await h.client.idle();
      final sent = h.server.to('customEvents').single;
      expect(sent.method, 'POST');
      expect(sent.path, '/api/v1/sdk/devices/$subscriberId/events');
      expect(sent.headers['X-Pushee-App-Key'], appKey);
      expect(
        sent.headers['X-Pushee-Device-Secret'],
        h.native.store[StorageKeys.deviceSecret],
      );
      expect(sent.headers['Content-Type'], startsWith('application/json'));
      expect(sent.json, {
        'events': [
          {
            'name': 'purchase',
            'properties': {'sku': 'A-1', 'price': 9.99, 'gift': false},
            'value': 9.99,
          },
        ],
      });
      expect(h.client.outbox, isEmpty);
      expect(h.native.store.containsKey(StorageKeys.outbox), isFalse);
    });

    test(
      'events tracked before registration wait, then go in batches of 50',
      () async {
        h = Harness();
        h.native.token = null;
        await h.start();
        for (var i = 0; i < 120; i++) {
          await h.client.trackEvent('e$i');
        }
        await h.client.idle();
        expect(h.server.to('customEvents'), isEmpty);
        expect(
          h.client.outbox.map((op) => (op.payload['events'] as List).length),
          [50, 50, 20],
        );

        h.native.emit({'type': 'token', 'token': iosToken});
        await h.client.idle();
        final batches = h.server.to('customEvents');
        expect(batches.map((s) => (s.json['events'] as List).length), [
          50,
          50,
          20,
        ]);
        expect(
          batches
              .expand((s) => s.json['events'] as List)
              .map((e) => (e as Map)['name']),
          [for (var i = 0; i < 120; i++) 'e$i'],
        );
        expect(h.client.outbox, isEmpty);
      },
    );

    test('events tracked before start are kept and sent', () async {
      h = Harness();
      final client = h.build();
      await client.trackEvent('app_open');
      await client.start();
      await client.idle();
      expect(h.server.to('customEvents').single.json['events'], [
        {'name': 'app_open'},
      ]);
    });

    test('the queue is bounded; the oldest events are dropped', () async {
      h = Harness();
      h.native.token = null;
      await h.start();
      for (var i = 0; i < h.client.maxCustomEvents + 30; i++) {
        await h.client.trackEvent('e$i');
      }
      final queued = h.client.outbox
          .expand((op) => op.payload['events'] as List)
          .map((e) => (e as Map)['name'])
          .toList();
      expect(queued, hasLength(h.client.maxCustomEvents));
      expect(queued.first, 'e30');
      expect(queued.last, 'e${h.client.maxCustomEvents + 29}');
    });

    test('422 drops the whole batch, logs once and is not retried', () async {
      h = Harness();
      await h.start();
      h.server.on('POST customEvents', [
        respond(422, {
          'message': 'The events.0.name field format is invalid.',
          'errors': {
            'events.0.name': ['The events.0.name field format is invalid.'],
          },
        }),
        respond(200, {'accepted': 1}),
      ]);
      await h.client.trackEvent('purchase');
      await h.client.idle();
      expect(h.server.to('customEvents'), hasLength(1));
      expect(h.sleeps, isEmpty);
      expect(h.client.outbox, isEmpty);
      final errors = h.errorLogs();
      expect(errors, hasLength(1));
      expect(errors.single, contains('customEvents request refused'));
      expect(errors.single, contains('HTTP 422'));

      await h.client.trackEvent('level_up');
      await h.client.idle();
      final sent = h.server.to('customEvents');
      expect(sent, hasLength(2));
      expect(sent[1].json['events'], [
        {'name': 'level_up'},
      ]);
    });

    test('5xx and network errors retry with backoff', () async {
      h = Harness();
      await h.start();
      h.server.on('POST customEvents', [
        respond(503, {'message': 'x'}),
        respond(500, {'message': 'x'}),
        respond(200, {'accepted': 1}),
      ]);
      await h.client.trackEvent('purchase');
      await h.client.idle();
      expect(h.server.to('customEvents'), hasLength(3));
      expect(h.sleeps, hasLength(2));
      expect(h.sleeps[0].inMilliseconds, inInclusiveRange(500, 1000));
      expect(h.sleeps[1].inMilliseconds, inInclusiveRange(1000, 2000));
      expect(h.client.outbox, isEmpty);
    });

    test('429 waits at least Retry-After', () async {
      h = Harness();
      await h.start();
      h.server.on('POST customEvents', [
        respond(
          429,
          {'message': 'Too Many Attempts.'},
          headers: {'retry-after': '30'},
        ),
        respond(200, {'accepted': 1}),
      ]);
      await h.client.trackEvent('purchase');
      await h.client.idle();
      expect(
        h.sleeps.single,
        greaterThanOrEqualTo(const Duration(seconds: 30)),
      );
      expect(h.server.to('customEvents'), hasLength(2));
    });

    test(
      '401 registers again and retries once; a second 401 gives up',
      () async {
        h = Harness();
        await h.start();
        h.server.on('POST customEvents', [
          respond(401, unauthenticated),
          respond(200, {'accepted': 1}),
        ]);
        await h.client.trackEvent('a');
        await h.client.idle();
        expect(h.server.to('devices'), hasLength(2));
        expect(h.server.to('customEvents'), hasLength(2));
        expect(h.client.outbox, isEmpty);

        h.server.on('POST customEvents', [respond(401, unauthenticated)]);
        await h.client.trackEvent('b');
        await h.client.idle();
        expect(h.server.to('devices'), hasLength(3));
        expect(h.server.to('customEvents'), hasLength(4));
        expect(h.client.outbox, isEmpty);
      },
    );

    test('queued events survive a relaunch and are sent later', () async {
      h = Harness();
      await h.start();
      h.server.offline = true;
      await h.client.trackEvent('a');
      await h.client.trackEvent('b', value: 3);
      await h.client.idle();
      expect(h.native.store[StorageKeys.outbox], contains('"name":"b"'));

      final offlineAttempts = h.server.to('customEvents').length;
      h.server.offline = false;
      h.now = h.now.add(const Duration(hours: 23));
      await h.relaunch();
      final afterRelaunch = h.server
          .to('customEvents')
          .skip(offlineAttempts)
          .toList();
      expect(
        afterRelaunch
            .expand((s) => s.json['events'] as List)
            .map((e) => (e as Map)['name']),
        ['a', 'b'],
      );
      expect(h.client.outbox, isEmpty);
      expect(h.native.store.containsKey(StorageKeys.outbox), isFalse);
    });

    test('queued events older than 24 hours are dropped', () async {
      h = Harness();
      await h.start();
      h.server.offline = true;
      await h.client.trackEvent('a');
      await h.client.idle();
      final attempts = h.server.to('customEvents').length;
      h.server.offline = false;
      h.now = h.now.add(const Duration(hours: 25));
      await h.relaunch();
      expect(h.server.to('customEvents'), hasLength(attempts));
      expect(h.client.outbox, isEmpty);
    });

    test('without consent events are dropped', () async {
      h = Harness(consentRequired: true);
      await h.start();
      await h.client.trackEvent('purchase');
      expect(h.client.outbox, isEmpty);
      await h.client.setConsentGiven(true);
      await h.client.idle();
      expect(h.server.to('customEvents'), isEmpty);
    });
  });

  group('notification attribution', () {
    late Harness h;

    tearDown(() async => h.dispose());

    Future<void> open(Harness h) async {
      h.native.emit({'type': 'opened', 'payload': _iosPayload});
      await h.client.idle();
    }

    Map<String, Object?> lastEvent(Harness h) =>
        ((h.server.to('customEvents').last.json['events'] as List).last as Map)
            .cast<String, Object?>();

    test(
      'events within 24 hours of an open carry the notification id',
      () async {
        h = Harness();
        await h.start();
        await open(h);
        h.now = h.now.add(const Duration(hours: 23, minutes: 59));
        await h.client.trackEvent('purchase', value: 9.99);
        await h.client.idle();
        expect(lastEvent(h), {
          'name': 'purchase',
          'value': 9.99,
          'notification': notificationId,
        });
      },
    );

    test('events after 24 hours do not', () async {
      h = Harness();
      await h.start();
      await open(h);
      h.now = h.now.add(const Duration(hours: 24, minutes: 1));
      await h.client.trackEvent('purchase');
      await h.client.idle();
      expect(lastEvent(h), {'name': 'purchase'});
    });

    test('a received push is not an open', () async {
      h = Harness();
      await h.start();
      h.native.emit({'type': 'received', 'payload': _iosPayload});
      await h.client.idle();
      await h.client.trackEvent('purchase');
      await h.client.idle();
      expect(lastEvent(h).containsKey('notification'), isFalse);
    });

    test(
      'an opened event reported by the app counts; the newest open wins',
      () async {
        h = Harness();
        await h.start();
        await open(h);
        h.now = h.now.add(const Duration(minutes: 5));
        await h.client.trackNotificationEvent(
          'n-second',
          PusheeEventType.opened,
        );
        await h.client.trackEvent('purchase');
        await h.client.idle();
        expect(lastEvent(h)['notification'], 'n-second');
      },
    );

    test('the last open survives a relaunch', () async {
      h = Harness();
      await h.start();
      await open(h);
      h.now = h.now.add(const Duration(hours: 2));
      await h.relaunch();
      await h.client.trackEvent('purchase');
      await h.client.idle();
      expect(lastEvent(h)['notification'], notificationId);
    });

    test(
      'a tap that launched the app attributes events tracked at once',
      () async {
        h = Harness();
        h.native.emit({'type': 'opened', 'payload': _iosPayload});
        await h.start();
        await h.client.trackEvent('purchase');
        await h.client.idle();
        expect(lastEvent(h)['notification'], notificationId);
      },
    );
  });

  test('PusheeApi.customEvents builds the request', () async {
    final requests = <http.Request>[];
    final api = PusheeApi(
      appKey: appKey,
      client: MockClient((r) async {
        requests.add(r);
        return json(200, {'accepted': 2});
      }),
    );
    final response = await api.customEvents(
      subscriberId: subscriberId,
      deviceSecret: 's' * 43,
      events: [
        {
          'name': 'purchase',
          'properties': {'sku': 'A-1'},
          'value': 9.99,
          'notification': notificationId,
        },
        {'name': 'level_up'},
      ],
    );
    expect(response.outcome, ApiOutcome.success);
    final r = requests.single;
    expect(r.method, 'POST');
    expect(
      r.url.toString(),
      'https://pushee.io/api/v1/sdk/devices/$subscriberId/events',
    );
    expect(r.headers['X-Pushee-App-Key'], appKey);
    expect(r.headers['X-Pushee-Device-Secret'], 's' * 43);
    expect(r.headers['Accept'], 'application/json');
    expect(jsonDecode(r.body), {
      'events': [
        {
          'name': 'purchase',
          'properties': {'sku': 'A-1'},
          'value': 9.99,
          'notification': notificationId,
        },
        {'name': 'level_up'},
      ],
    });
  });

  test('custom event batches round-trip through the persisted outbox', () {
    final op = OutboxOp(
      kind: OutboxKind.customEvents,
      payload: {
        'events': [
          {'name': 'a', 'value': 1},
        ],
      },
      createdAt: DateTime.utc(2026, 11, 2),
    );
    final decoded = OutboxOp.decodeAll(OutboxOp.encodeAll([op])).single;
    expect(decoded.kind, OutboxKind.customEvents);
    expect(decoded.payload, op.payload);
  });

  test('Pushee.trackEvent on the facade', () async {
    final native = FakeNative()..install();
    final requests = <http.Request>[];
    addTearDown(() async {
      await Pushee.debugReset();
      native.uninstall();
    });
    await Pushee.init(
      appKey,
      platform: MethodChannelPushee(),
      httpClient: MockClient((r) async {
        requests.add(r);
        return r.url.path.endsWith('/sdk/devices')
            ? json(201, registered())
            : json(200, {'accepted': 1});
      }),
      logLevel: PusheeLogLevel.none,
    );
    await Pushee.trackEvent('level_up', properties: {'level': 3});
    await Pushee.debugClient!.idle();
    expect(requests.map((r) => '${r.method} ${r.url.path}'), [
      'POST /api/v1/sdk/devices',
      'POST /api/v1/sdk/devices/$subscriberId/events',
    ]);
    expect(jsonDecode(requests.last.body), {
      'events': [
        {
          'name': 'level_up',
          'properties': {'level': 3},
        },
      ],
    });
    expect(() => Pushee.trackEvent('pushee_x'), throwsArgumentError);
  });
}
