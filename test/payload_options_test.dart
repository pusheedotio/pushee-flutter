// Push options in the payload (docs/sdk-contract.md): launch URL, silent
// push, Android large icon and grouping, iOS badge increment.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/platform.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('payload parsing', () {
    test('iOS: pushee.url is the launch URL', () {
      final n = PusheeNotification.fromApns({
        'aps': {
          'alert': {'title': 'Sale'},
        },
        'pushee': {'id': notificationId, 'url': 'https://acme.com/sale'},
      });
      expect(n.launchUrl, 'https://acme.com/sale');
      expect(n.silent, isFalse);
      expect(n.data, isEmpty);
    });

    test('iOS: only content-available is a silent push', () {
      final silent = PusheeNotification.fromApns({
        'aps': {'content-available': 1},
        'sync': 'orders',
        'pushee': {'id': notificationId},
      });
      expect(silent.silent, isTrue);
      expect(silent.data, {'sync': 'orders'});
      expect(silent.id, notificationId);

      final alert = PusheeNotification.fromApns({
        'aps': {'alert': 'Hi', 'content-available': 1},
      });
      expect(alert.silent, isFalse);
    });

    test('Android: pushee_url is the launch URL and stays in data', () {
      final n = PusheeNotification.fromFcm({
        'title': 'Sale',
        'data': {
          'pushee_id': notificationId,
          'pushee_url': 'acme://sale/1',
          'pushee_large_icon': 'ic_sale',
          'pushee_group': 'sales',
          'coupon': 'X1',
        },
      });
      expect(n.launchUrl, 'acme://sale/1');
      expect(n.data, {'pushee_url': 'acme://sale/1', 'coupon': 'X1'});
      expect(n.silent, isFalse);
    });

    test('Android: pushee_silent "true" is a silent push', () {
      final n = PusheeNotification.fromFcm({
        'data': {
          'pushee_id': notificationId,
          'pushee_silent': 'true',
          'sync': 'orders',
        },
      });
      expect(n.silent, isTrue);
      expect(n.data, {'sync': 'orders'});
      expect(n.title, isNull);
    });

    test('withActionId keeps launchUrl and silent', () {
      const n = PusheeNotification(
        id: 'n',
        launchUrl: 'https://a.b',
        silent: true,
      );
      final o = n.withActionId('x');
      expect(o.launchUrl, 'https://a.b');
      expect(o.silent, isTrue);
      expect(o.actionId, 'x');
    });
  });

  group('launch URL safety', () {
    test('accepts http(s) and app deep links', () {
      expect(
        PusheeClient.safeLaunchUrl('https://acme.com/a?b=1').toString(),
        'https://acme.com/a?b=1',
      );
      expect(PusheeClient.safeLaunchUrl('http://acme.com'), isNotNull);
      expect(
        PusheeClient.safeLaunchUrl(' acme://orders/1 ').toString(),
        'acme://orders/1',
      );
      expect(PusheeClient.safeLaunchUrl('mailto:hi@acme.com'), isNotNull);
    });

    test('refuses unsafe, empty and unparsable values', () {
      for (final raw in [
        null,
        '',
        '   ',
        'javascript:alert(1)',
        'JavaScript:alert(1)',
        'data:text/html,<b>x</b>',
        'file:///etc/passwd',
        'vbscript:x',
        '/relative/path',
        'no scheme',
        'https://',
        'http://[::1',
      ]) {
        expect(PusheeClient.safeLaunchUrl(raw), isNull, reason: '$raw');
      }
    });
  });

  group('opening the launch URL', () {
    late Harness h;
    tearDown(() async => h.dispose());

    Map<Object?, Object?> iosPayload(String url) => {
      'aps': {
        'alert': {'title': 'Sale'},
      },
      'pushee': {'id': notificationId, 'url': url},
    };

    test('a body tap opens it and still reports clicked', () async {
      h = Harness();
      await h.start();
      final opened = <PusheeNotification>[];
      h.bus.opened.stream.listen(opened.add);
      h.native.emit({
        'type': 'opened',
        'payload': iosPayload('https://acme.com/sale'),
      });
      await h.client.idle();
      await pumpEventQueue();
      expect(h.native.openedUrls, ['https://acme.com/sale']);
      expect(opened.single.launchUrl, 'https://acme.com/sale');
      expect(h.server.to('events').single.json['type'], 'clicked');
    });

    test('an action button tap does not open it', () async {
      h = Harness();
      await h.start();
      h.native.emit({
        'type': 'opened',
        'payload': iosPayload('https://acme.com/sale'),
        'actionId': 'track',
      });
      await h.client.idle();
      await pumpEventQueue();
      expect(h.native.openedUrls, isEmpty);
      expect(h.server.to('events').single.json['action'], 'track');
    });

    test('openLaunchUrl: false leaves it to the app', () async {
      h = Harness(openLaunchUrl: false);
      await h.start();
      final opened = <PusheeNotification>[];
      h.bus.opened.stream.listen(opened.add);
      h.native.emit({
        'type': 'opened',
        'payload': iosPayload('https://acme.com/sale'),
      });
      await h.client.idle();
      await pumpEventQueue();
      expect(h.native.openedUrls, isEmpty);
      expect(opened.single.launchUrl, 'https://acme.com/sale');
    });

    test('an unsafe URL is logged and not opened', () async {
      h = Harness();
      await h.start();
      h.native.emit({
        'type': 'opened',
        'payload': iosPayload('javascript:alert(1)'),
      });
      await h.client.idle();
      await pumpEventQueue();
      expect(h.native.openedUrls, isEmpty);
      expect(h.logs.where((l) => l.$2.contains('launch URL')), isNotEmpty);
      expect(h.server.to('events').single.json['type'], 'clicked');
    });

    test('Android deep link from the launch intent extras', () async {
      h = Harness(platform: 'android');
      h.native.emit({
        'type': 'opened',
        'payload': {
          'data': {'pushee_id': notificationId, 'pushee_url': 'acme://x/1'},
        },
      });
      await h.start();
      final opened = await h.bus.opened.stream.first;
      await pumpEventQueue();
      expect(opened.data['pushee_url'], 'acme://x/1');
      expect(h.native.openedUrls, ['acme://x/1']);
    });
  });

  group('silent push', () {
    late Harness h;
    tearDown(() async => h.dispose());

    test('Android: delivered to the received stream and reported', () async {
      h = Harness(platform: 'android');
      await h.start();
      final received = <PusheeNotification>[];
      h.bus.received.stream.listen(received.add);
      h.native.emit({
        'type': 'received',
        'payload': {
          'data': {
            'pushee_id': notificationId,
            'pushee_silent': 'true',
            'sync': '1',
          },
        },
      });
      await h.client.idle();
      expect(received.single.silent, isTrue);
      expect(received.single.data, {'sync': '1'});
      expect(h.server.to('events').single.json['type'], 'received');
    });

    test('iOS background push: delivered, not reported', () async {
      h = Harness();
      await h.start();
      final received = <PusheeNotification>[];
      h.bus.received.stream.listen(received.add);
      h.native.emit({
        'type': 'received',
        'background': true,
        'payload': {
          'aps': {'content-available': 1},
          'sync': '1',
          'pushee': {'id': notificationId},
        },
      });
      await h.client.idle();
      expect(received.single.silent, isTrue);
      expect(received.single.data, {'sync': '1'});
      expect(h.server.to('events'), isEmpty);
    });
  });

  group('badge count', () {
    late Harness h;
    tearDown(() async => h.dispose());

    test('setBadgeCount goes to the native layer, never below 0', () async {
      h = Harness();
      await h.start();
      await h.client.setBadgeCount(3);
      await h.client.setBadgeCount(-2);
      final args = h.native.calls
          .where((c) => c.method == 'setBadgeCount')
          .map((c) => (c.arguments as Map)['count'])
          .toList();
      expect(args, [3, 0]);
    });

    test('a native layer without it is ignored', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        MethodChannelPushee.methodChannel,
        (call) async => throw MissingPluginException(call.method),
      );
      await MethodChannelPushee().setBadgeCount(1);
      messenger.setMockMethodCallHandler(
        MethodChannelPushee.methodChannel,
        null,
      );
      h = Harness();
    });
  });

  // The native code has no test harness in this package; these pin the
  // decisions it makes.
  group('native sources', () {
    String read(String path) => File(path).readAsStringSync();

    test('Android: silent pushes are not shown, but reach Dart', () {
      final service = read(
        'android/src/main/kotlin/dev/pushee/pushee/PusheeMessagingService.kt',
      );
      expect(
        service,
        contains(
          '!PusheeNotificationRenderer.isSilent(data) && '
          'PusheePresentation.shouldPresent(payload)',
        ),
      );
      expect(service, contains('"type" to "received"'));
      final renderer = read(
        'android/src/main/kotlin/dev/pushee/pushee/PusheeNotificationRenderer.kt',
      );
      expect(renderer, contains('data["pushee_silent"] == "true"'));
      expect(renderer, contains('if (isSilent(data)) return'));
    });

    test('Android: large icon, group and summary', () {
      final renderer = read(
        'android/src/main/kotlin/dev/pushee/pushee/PusheeNotificationRenderer.kt',
      );
      expect(renderer, contains('largeIconSource(data["pushee_large_icon"])'));
      expect(renderer, contains('getIdentifier(source.name, "drawable"'));
      expect(renderer, contains('startsWith("https://")'));
      expect(renderer, contains('builder.setGroup(it)'));
      expect(renderer, contains('data["pushee_group_summary"]'));
      expect(renderer, contains('.setGroupSummary(true)'));
      expect(renderer, contains('("pushee_group:\$group").hashCode()'));
      expect(renderer, contains('activeInGroup > 1'));
      expect(renderer, contains('manager.activeNotifications'));
    });

    test('Android: launch intents keep every data key (pushee_url too)', () {
      final renderer = read(
        'android/src/main/kotlin/dev/pushee/pushee/PusheeNotificationRenderer.kt',
      );
      expect(renderer, contains('data.forEach { (k, v) -> putExtra(k, v) }'));
      final plugin = read(
        'android/src/main/kotlin/dev/pushee/pushee/PusheePlugin.kt',
      );
      expect(plugin, contains('"setBadgeCount" -> result.success(null)'));
    });

    test('iOS: background pushes reach Dart and complete', () {
      final plugin = read('ios/pushee/Sources/pushee/PusheePlugin.swift');
      expect(plugin, contains('didReceiveRemoteNotification userInfo'));
      expect(plugin, contains('"background": true'));
      expect(plugin, contains('completionHandler(.newData)'));
      expect(plugin, contains('case "setBadgeCount":'));
      expect(plugin, contains('setBadgeCount(count)'));
    });

    test('iOS: extension and plugin share the badge count', () {
      final nse = read(
        'ios/NotificationServiceExtension/NotificationService.swift',
      );
      final badge = read('ios/pushee/Sources/pushee/PusheeBadgeCount.swift');
      expect(nse, contains('"pushee.badgeCount"'));
      expect(badge, contains('"pushee.badgeCount"'));
      expect(nse, contains('"PusheeAppGroup"'));
      expect(badge, contains('"PusheeAppGroup"'));
      expect(nse, contains('pushee?["badge_increment"]'));
      expect(nse, contains('max(0, sum)'));
      expect(nse, contains('content.badge = NSNumber(value: badge)'));
    });
  });
}
