import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/outbox.dart';
import 'package:pushee/src/api.dart';
import 'package:http/http.dart' as http;
import 'package:pushee/src/validation.dart';

/// docs/sdk-contract.md, "payload-ios".
const payloadIos = '''
{
  "aps": {
    "alert": {
      "title": "Order shipped",
      "body": "Your order #1042 is on its way."
    },
    "sound": "default",
    "mutable-content": 1
  },
  "order_id": "1042",
  "deep_link": "acme://orders/1042",
  "pushee": {
    "image": "https://cdn.example.com/orders/1042.jpg",
    "actions": [
      {"id": "track", "title": "Track"},
      {"id": "dismiss", "title": "Dismiss"}
    ],
    "id": "01jc5x3k9m2v7n4q8r6t0y1zab"
  }
}''';

/// docs/sdk-contract.md, "payload-android".
const payloadAndroid = '''
{
  "notification": {
    "title": "Order shipped",
    "body": "Your order #1042 is on its way.",
    "image": "https://cdn.example.com/orders/1042.jpg"
  },
  "data": {
    "order_id": "1042",
    "deep_link": "acme://orders/1042",
    "pushee_actions": "[{\\"id\\":\\"track\\",\\"title\\":\\"Track\\"},{\\"id\\":\\"dismiss\\",\\"title\\":\\"Dismiss\\"}]",
    "pushee_image": "https://cdn.example.com/orders/1042.jpg",
    "pushee_id": "01jc5x3k9m2v7n4q8r6t0y1zab"
  },
  "android": {
    "collapse_key": "order-1042",
    "priority": "HIGH"
  }
}''';

void expectOrderShipped(PusheeNotification n) {
  expect(n.id, '01jc5x3k9m2v7n4q8r6t0y1zab');
  expect(n.title, 'Order shipped');
  expect(n.body, 'Your order #1042 is on its way.');
  expect(n.imageUrl, 'https://cdn.example.com/orders/1042.jpg');
  expect(n.data, {'order_id': '1042', 'deep_link': 'acme://orders/1042'});
  expect(n.actions, const [
    PusheeAction(id: 'track', title: 'Track'),
    PusheeAction(id: 'dismiss', title: 'Dismiss'),
  ]);
}

void main() {
  group('payload parsing', () {
    test('iOS userInfo from the contract', () {
      expectOrderShipped(
        PusheeNotification.fromApns(jsonDecode(payloadIos) as Map),
      );
    });

    test('Android message as the native layer forwards it', () {
      final message = jsonDecode(payloadAndroid) as Map;
      final notification = message['notification'] as Map;
      expectOrderShipped(
        PusheeNotification.fromFcm({
          'data': message['data'],
          'title': notification['title'],
          'body': notification['body'],
          'image': notification['image'],
        }),
      );
    });

    test('Android launch-intent extras: FCM keys are dropped', () {
      final message = jsonDecode(payloadAndroid) as Map;
      final n = PusheeNotification.fromFcm({
        'data': {
          ...(message['data'] as Map),
          'google.message_id': '0:123',
          'google.sent_time': '1',
          'gcm.n.e': '1',
          'from': '1234',
          'collapse_key': 'order-1042',
        },
      });
      expect(n.id, '01jc5x3k9m2v7n4q8r6t0y1zab');
      expect(n.data, {'order_id': '1042', 'deep_link': 'acme://orders/1042'});
    });

    test('a plain push without Pushee keys has no id', () {
      final n = PusheeNotification.fromApns({
        'aps': {'alert': 'Hello'},
      });
      expect(n.id, isNull);
      expect(n.body, 'Hello');
      expect(n.actions, isEmpty);
    });

    test('malformed pushee_actions is ignored', () {
      final n = PusheeNotification.fromFcm({
        'data': {'pushee_id': 'n1', 'pushee_actions': 'not json'},
      });
      expect(n.actions, isEmpty);
      expect(n.id, 'n1');
    });

    test('the fixtures still match docs/sdk-contract.md', () {
      final doc = File('../../docs/sdk-contract.md');
      if (!doc.existsSync()) {
        markTestSkipped('docs/sdk-contract.md is not in this checkout');
        return;
      }
      final text = doc.readAsStringSync();
      expect(text, contains(payloadIos.trim()));
      // The Dart string un-escapes \\" once; the doc has \" inside JSON.
      expect(text, contains(payloadAndroid.trim()));
    });
  });

  group('device secret and device id', () {
    test('secret: 43 chars of [A-Za-z0-9_-], at least 8 distinct', () {
      for (var i = 0; i < 200; i++) {
        final s = generateDeviceSecret();
        expect(s, matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
        expect(s.split('').toSet().length, greaterThanOrEqualTo(8));
      }
    });

    test('weak or malformed secrets are invalid', () {
      expect(isValidDeviceSecret('a' * 43), isFalse);
      expect(isValidDeviceSecret('too-short'), isFalse);
      expect(
        isValidDeviceSecret('k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo+/iXzBq'),
        isFalse,
      );
      expect(
        isValidDeviceSecret('k3Jx9Vb2Qm7Zt1Rw5Ys8Nc4Hd6Fg0LpAeUo-_iXzBq'),
        isTrue,
      );
    });

    test('device id is a v4 UUID within the contract rules', () {
      final id = generateDeviceId(Random(1));
      expect(
        id,
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
      expect(isValidDeviceId(id), isTrue);
    });
  });

  group('tag validation', () {
    test('accepts strings, numbers, booleans and null', () {
      expect(validateTags({'plan': 'pro', 'level': 7, 'ok': true, 'x': null}), {
        'plan': 'pro',
        'level': 7,
        'ok': true,
        'x': null,
      });
    });

    test('rejects what the server rejects', () {
      expect(() => validateTags({}), throwsArgumentError);
      expect(() => validateTags({'pushee_internal': 'x'}), throwsArgumentError);
      expect(() => validateTags({'PUSHEE_x': null}), throwsArgumentError);
      expect(() => validateTags({'bad key': 'x'}), throwsArgumentError);
      expect(() => validateTags({'k' * 65: 'x'}), throwsArgumentError);
      expect(() => validateTags({'k': 'v' * 257}), throwsArgumentError);
      expect(
        () => validateTags({
          'k': ['a'],
        }),
        throwsArgumentError,
      );
      expect(
        () => validateTags({
          'k': {'a': 1},
        }),
        throwsArgumentError,
      );
      expect(
        () => validateTags({for (var i = 0; i < 101; i++) 'k$i': null}),
        throwsArgumentError,
      );
      expect(
        validateTags({for (var i = 0; i < 100; i++) 'k$i': 'v'}).length,
        100,
      );
    });

    test('external id and identity hash', () {
      expect(validateExternalId(' user-42 '), 'user-42');
      expect(() => validateExternalId(''), throwsArgumentError);
      expect(() => validateExternalId('a' * 256), throwsArgumentError);
      expect(() => validateExternalId('a\nb'), throwsArgumentError);
      expect(
        validateIdentityHash(testVectorHashUpper),
        testVectorHashUpper.toLowerCase(),
      );
      expect(validateIdentityHash(null), isNull);
      expect(() => validateIdentityHash('not-a-hash'), throwsArgumentError);
    });
  });

  group('backoff', () {
    test('doubles with jitter and is capped', () {
      final b = Backoff(random: Random(3));
      for (var attempt = 0; attempt < 12; attempt++) {
        final expected = min(1000 * pow(2, attempt), 300000).toInt();
        final d = b.delay(attempt).inMilliseconds;
        expect(
          d,
          inInclusiveRange(expected ~/ 2, expected),
          reason: '$attempt',
        );
      }
    });

    test('429 waits at least Retry-After', () {
      final b = Backoff(random: Random(3));
      final r = PusheeApi.classify(
        http.Response('{}', 429, headers: {'retry-after': '42'}),
      );
      expect(
        b.forResponse(r, 0),
        greaterThanOrEqualTo(const Duration(seconds: 42)),
      );
    });
  });
}

const testVectorHashUpper =
    '86A7FC2883ACE458E6FE1FB45D4672E7A35ADC38383B0E1B0870CD6A42D1DDD8';
