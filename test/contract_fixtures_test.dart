// Replays the shared SDK contract fixtures (test/contract/contract-rules.json, a copy of
// sdks/contract/fixtures in the Pushee monorepo, kept identical by `node sdks/contract/sync.mjs`
// and checked against the real API by the server's SdkContractFixturesTest).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pushee/pushee.dart';
import 'package:pushee/src/api.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/validation.dart';

Map<String, Object?> _rules() =>
    (jsonDecode(File('test/contract/contract-rules.json').readAsStringSync())
            as Map)
        .cast<String, Object?>();

List<Map<String, Object?>> _cases(Map<String, Object?> rules, String key) =>
    ((rules[key] as Map)['cases'] as List)
        .map((c) => (c as Map).cast<String, Object?>())
        .toList();

/// The contract's retry outcome of an SDK classification.
String _outcome(ApiResponse response) {
  switch (response.outcome) {
    case ApiOutcome.success:
      return 'success';
    case ApiOutcome.network:
    case ApiOutcome.server:
    case ApiOutcome.rateLimited:
      return response.isRetryable ? 'retry' : 'not retryable';
    case ApiOutcome.unauthenticated:
      return 'unauthenticated';
    case ApiOutcome.subscriberLimitReached:
      return 'plan_limit';
    case ApiOutcome.notFound:
    case ApiOutcome.invalid:
    case ApiOutcome.clientError:
      return response.isRetryable ? 'retryable 4xx' : 'fail';
    case ApiOutcome.notModified:
      return 'not modified';
  }
}

bool _accepts(void Function() validate) {
  try {
    validate();
    return true;
  } on ArgumentError {
    return false;
  }
}

void main() {
  final rules = _rules();
  final examples =
      ((jsonDecode(
                    File(
                      'test/contract/contract-examples.json',
                    ).readAsStringSync(),
                  )
                  as Map)['examples']
              as Map)
          .cast<String, Object?>();

  group('retry rules', () {
    for (final c in _cases(rules, 'retry')) {
      test(c['name']! as String, () {
        final status = c['status'] as int?;
        final ApiResponse response;
        if (status == null) {
          // A network error or timeout never reaches classify(): send() answers this.
          response = const ApiResponse(ApiOutcome.network);
        } else {
          final body = c['body_example'] == null
              ? ''
              : jsonEncode(examples[c['body_example']]);
          response = PusheeApi.classify(
            http.Response(
              body,
              status,
              headers: {
                if (c['retry_after'] != null)
                  'retry-after': c['retry_after'] as String,
              },
            ),
          );
        }
        expect(_outcome(response), c['outcome']);
        if (c.containsKey('retry_after_seconds')) {
          expect(response.retryAfter?.inSeconds, c['retry_after_seconds']);
        }
        if (c['code'] != null) {
          expect(response.json?['code'], c['code']);
        }
      });
    }
  });

  group('tag rules (validateTags)', () {
    for (final c in _cases(rules, 'tags')) {
      test(c['name']! as String, () {
        final tags = (c['tags'] as Map).cast<String, Object?>();
        expect(_accepts(() => validateTags(tags)), c['valid']);
      });
    }
  });

  group('custom event rules (validateCustomEvent)', () {
    for (final c in _cases(rules, 'events')) {
      test(c['name']! as String, () {
        final event = (c['event'] as Map).cast<String, Object?>();
        expect(
          _accepts(
            () => validateCustomEvent(
              event['name'] as String,
              properties: (event['properties'] as Map?)
                  ?.cast<String, Object?>(),
              value: event['value'] as num?,
            ),
          ),
          c['valid'],
        );
      });
    }
  });

  group('payload parsing', () {
    void expectParsed(PusheeNotification n, Map<String, Object?> expected) {
      expect(n.id, expected['notification_id']);
      expect(n.title, expected['title']);
      expect(n.body, expected['body']);
      expect(n.imageUrl, expected['image']);
      expect(
        n.actions.map((a) => {'id': a.id, 'title': a.title}).toList(),
        expected['actions'],
      );
      expect(n.launchUrl, expected['launch_url']);
      expect(n.silent, expected['silent']);
      // The parsed data contains the customer's keys (an SDK may keep more).
      (expected['data'] as Map).forEach((key, value) {
        expect(n.data[key], value, reason: 'data.$key');
      });
    }

    for (final c in _cases(rules, 'payloads')) {
      final expected = (c['expect'] as Map).cast<String, Object?>();

      test('${c['name']}: iOS userInfo', () {
        expectParsed(
          PusheeNotification.fromApns(c['ios'] as Map<Object?, Object?>),
          expected,
        );
      });

      test('${c['name']}: Android FCM message', () {
        // The Android layer hands over `{data, title?, body?, image?}` from the shown notification.
        final android = c['android'] as Map;
        final notification = (android['notification'] as Map?) ?? const {};
        expectParsed(
          PusheeNotification.fromFcm({
            'data': android['data'],
            'title': notification['title'],
            'body': notification['body'],
            'image': notification['image'],
          }),
          expected,
        );
      });
    }
  });

  group('launch URL safety (PusheeClient.safeLaunchUrl)', () {
    for (final c in _cases(rules, 'launch_urls')) {
      test(c['url']! as String, () {
        expect(
          PusheeClient.safeLaunchUrl(c['url'] as String) != null,
          c['safe'],
        );
      });
    }
  });
}
