// PusheeInAppMessageHost in MaterialApp.builder: above the Navigator, so no
// Overlay is available (no tooltips) and the host brings its own Material.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/in_app/controller.dart';
import 'package:pushee/src/platform.dart';

import 'support/fakes.dart' as fakes;
import 'support/in_app_fakes.dart';

void main() {
  late FakeBackend backend;
  late InAppController controller;
  late PusheeInAppMessages messages;
  late int appTaps;
  var now = DateTime.utc(2026, 11, 2, 12);

  Future<void> pumpApp(WidgetTester tester) async {
    appTaps = 0;
    unawaited(controller.attach(backend));
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) =>
            PusheeInAppMessageHost(messages: messages, child: child!),
        home: Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => appTaps++,
              child: const Text('App button'),
            ),
          ),
        ),
      ),
    );
  }

  // Controller futures complete through microtasks of the test's fake
  // async zone: pump instead of awaiting them.
  Future<void> show(WidgetTester tester, Map<String, Object?> message) async {
    backend.responses = [
      ok([message]),
    ];
    now = now.add(const Duration(minutes: 2));
    unawaited(controller.startSession());
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
  }

  setUp(() {
    backend = FakeBackend();
    controller = InAppController(clock: () => now);
    messages = PusheeInAppMessages(controller);
  });

  tearDown(() => controller.detach());

  testWidgets('modal: texts and buttons; a button reports click and closes', (
    tester,
  ) async {
    await pumpApp(tester);
    PusheeInAppClick? clicked;
    messages.setClickListener((click) => clicked = click);
    await show(
      tester,
      wireMessage(
        'm',
        buttons: [
          {
            'id': 'ok',
            'label': 'Got it',
            'action': {'type': 'dismiss'},
          },
          {
            'id': 'later',
            'label': 'Later',
            'style': 'secondary',
            'action': {'type': 'dismiss'},
          },
        ],
      ),
    );

    expect(find.text('Title m'), findsOneWidget);
    expect(find.text('Body m'), findsOneWidget);
    expect(find.text('Got it'), findsOneWidget);
    expect(find.text('Later'), findsOneWidget);

    await tester.tap(find.text('Got it'));
    await tester.pump();
    expect(find.text('Title m'), findsNothing);
    expect(clicked?.buttonId, 'ok');
    expect(backend.reports.last, ('m', 'click', 'ok'));
  });

  testWidgets('modal: the close button and a tap outside report dismiss', (
    tester,
  ) async {
    await pumpApp(tester);
    await show(tester, wireMessage('m'));
    await tester.tap(find.byKey(const ValueKey('pushee-iam-close')));
    await tester.pump();
    expect(find.text('Title m'), findsNothing);
    expect(backend.reports.last, ('m', 'dismiss', null));

    await show(tester, wireMessage('n', layout: 'card'));
    // Behind the modal barrier the app does not get the tap.
    await tester.tapAt(const Offset(5, 5));
    await tester.pump();
    expect(find.text('Title n'), findsNothing);
    expect(backend.reports.last, ('n', 'dismiss', null));
    expect(appTaps, 0);
  });

  testWidgets('banner: the app behind stays usable; swipe dismisses', (
    tester,
  ) async {
    await pumpApp(tester);
    await show(tester, wireMessage('b', layout: 'banner_top'));
    expect(find.text('Title b'), findsOneWidget);

    await tester.tap(find.text('App button'));
    expect(appTaps, 1);
    expect(find.text('Title b'), findsOneWidget);

    await tester.fling(find.text('Title b'), const Offset(0, -400), 2000);
    await tester.pumpAndSettle();
    expect(find.text('Title b'), findsNothing);
    expect(backend.reports.last, ('b', 'dismiss', null));
  });

  testWidgets('banner_bottom closes after dismiss_after_seconds', (
    tester,
  ) async {
    await pumpApp(tester);
    await show(
      tester,
      wireMessage('b', layout: 'banner_bottom', dismissAfterSeconds: 3),
    );
    expect(find.text('Title b'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Title b'), findsNothing);
    expect(backend.reports.last, ('b', 'dismiss', null));
  });

  testWidgets('fullscreen uses dark_colors in dark mode', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await pumpApp(tester);
    final message = wireMessage('f', layout: 'fullscreen');
    (message['content'] as Map)['dark_colors'] = {
      'background': '#000000',
      'text': '#EEEEEE',
      'button_background': '#FFFFFF',
      'button_text': '#000000',
      'overlay': '#00000080',
    };
    await show(tester, message);

    final title = tester.widget<Text>(find.text('Title f'));
    expect(title.style?.color, const Color(0xFFEEEEEE));
    expect(
      find.byWidgetPredicate(
        (w) => w is ColoredBox && w.color == const Color(0xFF000000),
      ),
      findsOneWidget,
    );
  });

  testWidgets('Pushee.init: session start fetches and the host shows it', (
    tester,
  ) async {
    final native = fakes.FakeNative()..install();
    final server = fakes.FakeServer();
    server.on('GET in-app-messages', [
      fakes.respond(
        200,
        {
          'messages': [wireMessage('welcome')],
        },
        headers: {'etag': '"1"'},
      ),
    ]);
    addTearDown(() async {
      await Pushee.debugReset();
      native.uninstall();
    });
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    Pushee.inAppMessages.addTrigger('early', 1);
    await tester.runAsync(
      () => Pushee.init(
        fakes.appKey,
        platform: MethodChannelPushee(),
        httpClient: server.client,
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );

    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => PusheeInAppMessageHost(child: child!),
        home: const SizedBox(),
      ),
    );
    expect(find.text('Title welcome'), findsOneWidget);
    expect(Pushee.inAppMessages.triggers, {'early': 1});

    final get = server.to('in-app-messages').single;
    expect(get.request.url.queryParameters['language'], isNotEmpty);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    expect(server.to('iam-events').single.json, {'type': 'impression'});
    expect(native.store['iam_cache'], contains('welcome'));
  });
}
