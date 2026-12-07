// In-app messages over the real client: the HTTP contract
// (docs/sdk-contract.md, In-app messages), 401 recovery and the outbox.
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pushee/src/api.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/outbox.dart';

import 'support/fakes.dart';

const messageId = '01jc5x3k9m2v7n4q8r6t0y1msg';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Harness h;

  tearDown(() async => h.dispose());

  group('GET in-app-messages', () {
    test(
      'sends language, If-None-Match and the device headers; returns ETag',
      () async {
        h = Harness();
        await h.start();
        h.server.on('GET in-app-messages', [
          respond(200, {'messages': []}, headers: {'etag': '"abc"'}),
        ]);

        final response = await h.client.fetchInAppMessages(
          etag: '"old"',
          language: 'de-AT',
        );
        expect(response!.outcome, ApiOutcome.success);
        expect(response.etag, '"abc"');

        final sent = h.server.to('in-app-messages').single;
        expect(sent.method, 'GET');
        expect(
          sent.request.url.path,
          '/api/v1/sdk/devices/$subscriberId/in-app-messages',
        );
        expect(sent.request.url.queryParameters, {'language': 'de-AT'});
        expect(sent.headers['If-None-Match'], '"old"');
        expect(sent.headers['X-Pushee-App-Key'], appKey);
        expect(
          sent.headers['X-Pushee-Device-Secret'],
          h.native.store[StorageKeys.deviceSecret],
        );
        expect(sent.headers.containsKey('Content-Type'), isFalse);
        expect(sent.request.body, isEmpty);
      },
    );

    test('no etag, no language: neither header nor query', () async {
      h = Harness();
      await h.start();
      await h.client.fetchInAppMessages();
      final sent = h.server.to('in-app-messages').single;
      expect(sent.request.url.hasQuery, isFalse);
      expect(sent.headers.containsKey('If-None-Match'), isFalse);
    });

    test('304 is notModified, with an empty body', () async {
      h = Harness();
      await h.start();
      h.server.on('GET in-app-messages', [respondEmpty(304)]);
      final response = await h.client.fetchInAppMessages(etag: '"abc"');
      expect(response!.outcome, ApiOutcome.notModified);
      expect(response.json, isNull);
      expect(response.isRetryable, isFalse);
    });

    test('401 registers again once and retries once', () async {
      h = Harness();
      await h.start();
      h.server.on('GET in-app-messages', [
        respond(401, unauthenticated),
        respond(200, {'messages': []}, headers: {'etag': '"x"'}),
      ]);
      final response = await h.client.fetchInAppMessages();
      expect(response!.outcome, ApiOutcome.success);
      expect(h.server.to('devices'), hasLength(2));
      expect(h.server.to('in-app-messages'), hasLength(2));
    });

    test('a second 401 is returned, not looped', () async {
      h = Harness();
      await h.start();
      h.server.on('GET in-app-messages', [respond(401, unauthenticated)]);
      final response = await h.client.fetchInAppMessages();
      expect(response!.outcome, ApiOutcome.unauthenticated);
      expect(h.server.to('in-app-messages'), hasLength(2));
    });

    test('not registered or no consent: nothing is sent', () async {
      h = Harness();
      h.native.token = null;
      await h.start();
      expect(await h.client.fetchInAppMessages(), isNull);

      await h.dispose();
      h = Harness(consentRequired: true);
      await h.start();
      expect(await h.client.fetchInAppMessages(), isNull);
      expect(h.server.sent, isEmpty);
    });
  });

  group('events through the outbox', () {
    test('impression, click with button_id, dismiss', () async {
      h = Harness();
      await h.start();
      await h.client.trackInAppEvent(messageId, 'impression');
      await h.client.trackInAppEvent(messageId, 'click', buttonId: 'upgrade');
      await h.client.trackInAppEvent(messageId, 'dismiss', buttonId: 'ignored');
      await h.client.idle();

      final sent = h.server.to('iam-events');
      expect(sent.map((s) => s.request.url.path).toSet(), {
        '/api/v1/sdk/devices/$subscriberId/in-app-messages/$messageId/events',
      });
      expect(sent.map((s) => s.json).toList(), [
        {'type': 'impression'},
        {'type': 'click', 'button_id': 'upgrade'},
        {'type': 'dismiss'},
      ]);
      // In-app events are not push events.
      expect(h.server.to('events'), isEmpty);
      expect(h.client.outbox, isEmpty);
    });

    test('persisted while offline, sent on the next launch', () async {
      h = Harness();
      await h.start();
      h.server.offline = true;
      await h.client.trackInAppEvent(messageId, 'impression');
      await h.client.idle();
      expect(h.client.outbox.single.kind, OutboxKind.inAppEvent);
      expect(h.native.store[StorageKeys.outbox], contains('inAppEvent'));

      h.server.offline = false;
      await h.relaunch();
      expect(
        h.server.to('iam-events').where((s) => s.json['type'] == 'impression'),
        isNotEmpty,
      );
      expect(h.client.outbox, isEmpty);
    });

    test('dropped after the event TTL, like push events', () async {
      h = Harness();
      await h.start();
      h.server.offline = true;
      await h.client.trackInAppEvent(messageId, 'impression');
      await h.client.idle();
      final attempts = h.server.to('iam-events').length;

      h.server.offline = false;
      h.now = h.now.add(const Duration(hours: 2));
      await h.client.onForeground();
      await h.client.idle();
      expect(h.server.to('iam-events'), hasLength(attempts));
      expect(h.client.outbox, isEmpty);
    });

    test('a 401 re-registers and retries once', () async {
      h = Harness();
      await h.start();
      h.server.on('POST iam-events', [
        respond(401, unauthenticated),
        respondEmpty(204),
      ]);
      await h.client.trackInAppEvent(messageId, 'impression');
      await h.client.idle();
      expect(h.server.to('devices'), hasLength(2));
      expect(h.server.to('iam-events'), hasLength(2));
      expect(h.client.outbox, isEmpty);
    });

    test('no consent: dropped', () async {
      h = Harness(consentRequired: true);
      await h.start();
      await h.client.trackInAppEvent(messageId, 'impression');
      expect(h.client.outbox, isEmpty);
    });
  });

  test('push events still route to POST /sdk/events', () async {
    h = Harness();
    await h.start();
    final response = await PusheeApi(appKey: appKey, client: h.server.client)
        .event(
          subscriberId: subscriberId,
          deviceSecret: 'x' * 43,
          notificationId: notificationId,
          type: 'clicked',
        );
    expect(response.outcome, ApiOutcome.success);
    expect(h.server.to('events'), hasLength(1));
    expect(h.server.to('iam-events'), isEmpty);
  });

  test('classify: ETag header, 304', () {
    final r = PusheeApi.classify(
      http.Response('', 304, headers: {'etag': 'W/"1"'}),
    );
    expect(r.outcome, ApiOutcome.notModified);
    expect(r.etag, 'W/"1"');
    expect(PusheeApi.classify(http.Response('{}', 200)).etag, isNull);
  });

  test('openUrl goes to the native layer', () async {
    h = Harness();
    await h.start();
    expect(
      await h.client.openUrl(Uri.parse('https://example.com/a?b=1')),
      isTrue,
    );
    expect(h.native.openedUrls, ['https://example.com/a?b=1']);
  });
}
