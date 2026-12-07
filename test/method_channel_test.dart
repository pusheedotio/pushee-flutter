import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/platform.dart';

import 'support/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('MethodChannelPushee', () {
    final calls = <MethodCall>[];
    Object? Function(MethodCall call) answer = (_) => null;

    setUp(() {
      calls.clear();
      messenger.setMockMethodCallHandler(MethodChannelPushee.methodChannel, (
        call,
      ) async {
        calls.add(call);
        return answer(call);
      });
    });

    tearDown(
      () => messenger.setMockMethodCallHandler(
        MethodChannelPushee.methodChannel,
        null,
      ),
    );

    test('uses the channel dev.pushee/pushee and parses initialize', () async {
      answer = (_) => {
        'platform': 'ios',
        'appIdentifier': 'com.acme.app',
        'apnsEnvironment': 'production',
        'timezone': 'Europe/Berlin',
        'language': 'de-DE',
        'country': 'DE',
        'appVersion': '2.4.1',
        'osVersion': '17.4.1',
        'deviceModel': 'iPhone15,2',
        'notificationsEnabled': true,
      };
      final info = await MethodChannelPushee().initialize();
      expect(MethodChannelPushee.methodChannel.name, 'dev.pushee/pushee');
      expect(MethodChannelPushee.eventChannel.name, 'dev.pushee/pushee_events');
      expect(calls.single.method, 'initialize');
      expect(info.platform, 'ios');
      expect(info.appIdentifier, 'com.acme.app');
      expect(info.apnsEnvironment, 'production');
      expect(info.appVersion, '2.4.1');
      expect(info.osVersion, '17.4.1');
      expect(info.deviceModel, 'iPhone15,2');
      expect(info.notificationsEnabled, isTrue);
    });

    test('secure storage arguments', () async {
      answer = (call) => call.method == 'secureRead' ? 'v' : true;
      final p = MethodChannelPushee();
      expect(await p.secureWrite('k', 'v'), isTrue);
      expect(await p.secureRead('k'), 'v');
      await p.secureDelete('k');
      expect(calls.map((c) => c.method), [
        'secureWrite',
        'secureRead',
        'secureDelete',
      ]);
      expect(calls[0].arguments, {'key': 'k', 'value': 'v'});
      expect(calls[1].arguments, {'key': 'k'});
      expect(calls[2].arguments, {'key': 'k'});
    });

    test('a failing native write is reported as false', () async {
      answer = (_) => throw PlatformException(code: 'keychain', message: 'x');
      expect(await MethodChannelPushee().secureWrite('k', 'v'), isFalse);
    });

    test(
      'firebase_not_configured becomes PusheeConfigurationException',
      () async {
        answer = (_) => throw PlatformException(
          code: 'firebase_not_configured',
          message: 'no google-services.json',
        );
        expect(
          MethodChannelPushee().getToken(),
          throwsA(isA<PusheeConfigurationException>()),
        );
      },
    );

    test('permission, enabled state and token rotation', () async {
      answer = (call) => switch (call.method) {
        'requestPermission' => true,
        'notificationsEnabled' => false,
        'rotateToken' => 'new',
        _ => null,
      };
      final p = MethodChannelPushee();
      expect(await p.requestPermission(), isTrue);
      expect(await p.notificationsEnabled(), isFalse);
      expect(await p.rotateToken(), 'new');
    });
  });

  group('Pushee facade', () {
    late FakeNative native;
    late List<http.Request> requests;

    setUp(() {
      native = FakeNative()..install();
      requests = [];
    });

    tearDown(() async {
      await Pushee.debugReset();
      native.uninstall();
    });

    test('calls before init throw StateError', () {
      expect(() => Pushee.setTags({'a': 'b'}), throwsStateError);
      expect(Pushee.subscriberId, isNull);
    });

    test('init registers and streams buffer the launch tap', () async {
      native.emit({
        'type': 'opened',
        'payload': {
          'aps': {
            'alert': {'title': 'Hi'},
          },
          'pushee': {'id': notificationId},
        },
      });
      await Pushee.init(
        appKey,
        platform: MethodChannelPushee(),
        httpClient: MockClient((r) async {
          requests.add(r);
          return r.url.path.endsWith('/devices')
              ? json(201, registered())
              : http.Response('', 204);
        }),
        logLevel: PusheeLogLevel.none,
      );
      await Pushee.debugClient!.idle();
      expect(Pushee.subscriberId, subscriberId);

      // Subscribing after init still gets the tap that launched the app.
      final opened = await Pushee.onNotificationOpened.first;
      expect(opened.id, notificationId);
      expect(opened.title, 'Hi');

      await Pushee.removeTags(['plan']);
      await Pushee.debugClient!.idle();
      expect(requests.map((r) => '${r.method} ${r.url.path}'), [
        'POST /api/v1/sdk/devices',
        'POST /api/v1/sdk/events',
        'PUT /api/v1/sdk/devices/$subscriberId/tags',
      ]);
    });
  });
}
