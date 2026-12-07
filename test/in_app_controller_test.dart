// The in-app controller (docs/in-app-messages.md, "What the SDK does") with
// a fake backend, a fake clock and fake timers.
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/src/in_app/controller.dart';
import 'package:pushee/src/in_app/models.dart';

import 'support/in_app_fakes.dart';

void main() {
  late FakeTime time;
  late FakeBackend backend;
  late InAppController c;

  Future<InAppController> attach({FakeBackend? using}) async {
    final controller = InAppController(clock: time.clock, timer: time.timer);
    await controller.attach(using ?? backend);
    return controller;
  }

  Future<void> foreground() async {
    c.lifecycleChanged(AppLifecycleState.resumed);
    await pumpMicrotasks();
  }

  Future<void> background(Duration forHowLong) async {
    c.lifecycleChanged(AppLifecycleState.inactive);
    c.lifecycleChanged(AppLifecycleState.hidden);
    c.lifecycleChanged(AppLifecycleState.paused);
    await time.advance(forHowLong);
  }

  setUp(() async {
    time = FakeTime();
    backend = FakeBackend();
    c = await attach();
  });

  group('session start', () {
    test(
      'fetches, caches, shows the session_start message, reports impression',
      () async {
        backend.responses = [
          ok([wireMessage('a')]),
        ];
        await foreground();

        expect(backend.fetchedWithEtag, [null]);
        expect(c.current.value?.id, 'a');
        expect(backend.reports, [('a', 'impression', null)]);
        expect(c.localState['a']!.count, 1);
        expect(c.localState['a']!.lastShownAt, time.now);

        final cache = jsonDecode(backend.store[InAppStorageKeys.cache]!) as Map;
        expect(cache['etag'], '"v1"');
        expect(cache['subscriber_id'], 'sub_1');
        expect((cache['messages'] as List).single['id'], 'a');
        final state = jsonDecode(backend.store[InAppStorageKeys.state]!) as Map;
        expect(state['messages']['a']['count'], 1);
      },
    );

    test('offline: the cache from an earlier launch is used', () async {
      backend.responses = [
        ok([wireMessage('a')]),
      ];
      await foreground();
      c.dismiss(c.current.value!);

      // A new process with the same storage.
      c.detach();
      backend.responses = [];
      c = await attach();
      await foreground();
      expect(backend.fetchedWithEtag.last, '"v1"');
      expect(c.current.value?.id, 'a');
    });

    test('304 keeps the cache; 5xx and 429 fall back to it', () async {
      backend.responses = [
        ok([wireMessage('a')]),
      ];
      await foreground();
      c.dismiss(c.current.value!);

      for (final answer in [
        status(304),
        status(503),
        status(429, headers: {'retry-after': '600'}),
      ]) {
        backend.responses = [answer];
        await background(const Duration(minutes: 31));
        await foreground();
        expect(c.current.value?.id, 'a', reason: '${answer.status}');
        c.dismiss(c.current.value!);
      }
      // Retry-After (600 s) still running at the next session: no request.
      final fetches = backend.fetchedWithEtag.length;
      await background(const Duration(minutes: 1));
      c.lifecycleChanged(AppLifecycleState.resumed);
      await c.startSession();
      expect(backend.fetchedWithEtag, hasLength(fetches));
    });

    test('at most one fetch a minute', () async {
      backend.responses = [ok([])];
      await foreground();
      await c.startSession();
      expect(backend.fetchedWithEtag, hasLength(1));
      await time.advance(const Duration(minutes: 1));
      await c.startSession();
      expect(backend.fetchedWithEtag, hasLength(2));
    });

    test(
      '30 minutes in the background start a new session; less does not',
      () async {
        backend.responses = [
          ok([wireMessage('a')]),
        ];
        await foreground();
        c.dismiss(c.current.value!);

        await background(const Duration(minutes: 29));
        await foreground();
        expect(c.current.value, isNull);
        expect(backend.fetchedWithEtag, hasLength(1));

        // `inactive` alone (system dialog) is not background.
        c.lifecycleChanged(AppLifecycleState.inactive);
        await time.advance(const Duration(hours: 1));
        await foreground();
        expect(backend.fetchedWithEtag, hasLength(1));

        await background(const Duration(minutes: 30));
        await foreground();
        expect(backend.fetchedWithEtag, hasLength(2));
        expect(c.current.value?.id, 'a');
      },
    );

    test('not registered yet: fetches once the device registers', () async {
      backend.subscriberId = null;
      backend.responses = [
        ok([
          wireMessage(
            'a',
            triggers: [
              {'type': 'trigger', 'key': 'x', 'op': 'exists'},
            ],
          ),
        ]),
      ];
      c.addTrigger('x', true);
      await foreground();
      expect(backend.fetchedWithEtag, isEmpty);

      backend.subscriberId = 'sub_1';
      await c.onRegistered();
      expect(backend.fetchedWithEtag, hasLength(1));
      expect(c.current.value?.id, 'a');
    });

    test('a cache that belongs to another subscriber is never shown', () async {
      backend.responses = [
        ok([wireMessage('a')]),
      ];
      await foreground();
      c.detach();

      backend.subscriberId = 'sub_2';
      backend.responses = [];
      c = await attach();
      await foreground();
      expect(backend.fetchedWithEtag.last, isNull);
      expect(c.current.value, isNull);
    });

    test('nothing without consent', () async {
      backend.allowed = false;
      backend.responses = [
        ok([wireMessage('a')]),
      ];
      await foreground();
      expect(backend.fetchedWithEtag, isEmpty);
      expect(c.current.value, isNull);
    });
  });

  group('evaluation', () {
    test('triggers, events and one message at a time', () async {
      backend.responses = [
        ok([
          wireMessage(
            'level',
            priority: 1,
            triggers: [
              {'type': 'trigger', 'key': 'level', 'op': 'gt', 'value': 4},
            ],
          ),
          wireMessage(
            'checkout',
            triggers: [
              {'type': 'event', 'name': 'checkout_done'},
            ],
          ),
        ]),
      ];
      await foreground();
      expect(c.current.value, isNull);

      c.addTrigger('level', 3);
      await pumpMicrotasks();
      expect(c.current.value, isNull);
      c.addTrigger('level', 5);
      await pumpMicrotasks();
      expect(c.current.value?.id, 'level');

      // While a message is on screen nothing else is shown.
      await c.triggerEvent('checkout_done');
      expect(c.current.value?.id, 'level');
      c.dismiss(c.current.value!);
      expect(backend.reports.last, ('level', 'dismiss', null));

      // Events are moments: the earlier one was not queued.
      expect(c.current.value, isNull);
      await c.triggerEvent('checkout_done');
      expect(c.current.value?.id, 'checkout');
    });

    test('pause skips evaluations; resume evaluates states', () async {
      backend.responses = [
        ok([
          wireMessage(
            'evt',
            triggers: [
              {'type': 'event', 'name': 'e'},
            ],
          ),
          wireMessage(
            'state',
            triggers: [
              {'type': 'trigger', 'key': 'k', 'op': 'eq', 'value': '1'},
            ],
          ),
        ]),
      ];
      await foreground();
      c.pause();
      await c.triggerEvent('e');
      c.addTrigger('k', 1);
      await pumpMicrotasks();
      expect(c.current.value, isNull);
      c.resume();
      await pumpMicrotasks();
      expect(c.current.value?.id, 'state');
    });

    test('session_time fires with a timer; a new session re-arms it', () async {
      backend.responses = [
        ok([
          wireMessage(
            'timed',
            triggers: [
              {'type': 'session_time', 'seconds': 30},
            ],
          ),
        ]),
      ];
      await foreground();
      expect(c.current.value, isNull);
      await time.advance(const Duration(seconds: 29));
      expect(c.current.value, isNull);
      await time.advance(const Duration(seconds: 1));
      expect(c.current.value?.id, 'timed');
      c.dismiss(c.current.value!);

      await background(const Duration(minutes: 31));
      await foreground();
      expect(c.current.value, isNull);
      await time.advance(const Duration(seconds: 30));
      expect(c.current.value?.id, 'timed');
    });

    test('nothing is shown in the background', () async {
      backend.responses = [
        ok([
          wireMessage(
            'evt',
            triggers: [
              {'type': 'event', 'name': 'e'},
            ],
          ),
        ]),
      ];
      await foreground();
      c.lifecycleChanged(AppLifecycleState.paused);
      await c.triggerEvent('e');
      expect(c.current.value, isNull);
    });

    test('every_session: once per session, again in the next', () async {
      backend.responses = [
        ok([
          wireMessage(
            'a',
            triggers: [
              {'type': 'event', 'name': 'e'},
            ],
          ),
        ]),
      ];
      await foreground();
      await c.triggerEvent('e');
      c.dismiss(c.current.value!);
      await c.triggerEvent('e');
      expect(c.current.value, isNull);

      await background(const Duration(minutes: 30));
      await foreground();
      await c.triggerEvent('e');
      expect(c.current.value?.id, 'a');
      expect(c.localState['a']!.count, 2);
    });

    test('a cached message past ends_at is not shown', () async {
      backend.responses = [
        ok([wireMessage('a', endsAt: '2026-11-02T12:00:30Z')]),
      ];
      await foreground();
      c.dismiss(c.current.value!);
      await background(const Duration(minutes: 31));
      backend.responses = [];
      await foreground();
      expect(c.current.value, isNull);
    });
  });

  group('buttons', () {
    Future<PusheeInAppMessage> showWith(Map<String, Object?> action) async {
      backend.responses = [
        ok([
          wireMessage(
            'a',
            buttons: [
              {'id': 'b1', 'label': 'Go', 'action': action},
            ],
          ),
          wireMessage(
            'follow',
            triggers: [
              {'type': 'event', 'name': 'promo_tapped'},
            ],
          ),
        ]),
      ];
      await foreground();
      return c.current.value!;
    }

    test(
      'click reported with button_id, listener first, then the action',
      () async {
        final order = <String>[];
        c.clickListener = (click) {
          order.add(
            'listener ${click.messageId} ${click.buttonId} ${click.action.type.name}',
          );
          expect(backend.opened, isEmpty);
        };
        final m = await showWith({
          'type': 'open_url',
          'url': 'https://example.com/x',
        });
        await c.buttonTapped(m, m.content.buttons.single);
        expect(order, ['listener a b1 openUrl']);
        expect(backend.opened, [Uri.parse('https://example.com/x')]);
        expect(backend.reports, [
          ('a', 'impression', null),
          ('a', 'click', 'b1'),
        ]);
        expect(c.current.value, isNull);
      },
    );

    test('deep_link goes to the app handler first, then the OS', () async {
      final handled = <Uri>[];
      c.deepLinkHandler = (url) {
        handled.add(url);
        return true;
      };
      var m = await showWith({'type': 'deep_link', 'url': 'myapp://upgrade'});
      await c.buttonTapped(m, m.content.buttons.single);
      expect(handled, [Uri.parse('myapp://upgrade')]);
      expect(backend.opened, isEmpty);

      c.deepLinkHandler = (_) => false;
      await background(const Duration(minutes: 31));
      await time.advance(const Duration(minutes: 1));
      await foreground();
      m = c.current.value!;
      await c.buttonTapped(m, m.content.buttons.single);
      expect(backend.opened, [Uri.parse('myapp://upgrade')]);
    });

    test('set_tag, request_push_permission, track_event', () async {
      var m = await showWith({
        'type': 'set_tag',
        'key': 'plan',
        'value': 'pro',
      });
      await c.buttonTapped(m, m.content.buttons.single);
      expect(backend.tags, {'plan': 'pro'});

      backend.responses = [
        ok([
          wireMessage(
            'p',
            buttons: [
              {
                'id': 'b',
                'label': 'Allow',
                'action': {'type': 'request_push_permission'},
              },
            ],
          ),
        ]),
      ];
      await background(const Duration(minutes: 31));
      await foreground();
      m = c.current.value!;
      await c.buttonTapped(m, m.content.buttons.single);
      expect(backend.permissionRequests, 1);

      backend.responses = [
        ok([
          wireMessage(
            't',
            buttons: [
              {
                'id': 'b',
                'label': 'Go',
                'action': {'type': 'track_event', 'name': 'promo_tapped'},
              },
            ],
          ),
          wireMessage(
            'follow',
            triggers: [
              {'type': 'event', 'name': 'promo_tapped'},
            ],
          ),
        ]),
      ];
      await background(const Duration(minutes: 31));
      await foreground();
      m = c.current.value!;
      expect(m.id, 't');
      await c.buttonTapped(m, m.content.buttons.single);
      // The local event shows the follow-up message.
      expect(c.current.value?.id, 'follow');
    });

    test('a stale tap (message already closed) does nothing', () async {
      final m = await showWith({'type': 'dismiss'});
      c.dismiss(m);
      await c.buttonTapped(m, m.content.buttons.single);
      c.dismiss(m);
      expect(backend.reports.map((r) => r.$2), ['impression', 'dismiss']);
    });
  });

  test('banners close themselves after dismiss_after_seconds', () async {
    backend.responses = [
      ok([wireMessage('b', layout: 'banner_top', dismissAfterSeconds: 5)]),
    ];
    await foreground();
    expect(c.current.value?.id, 'b');
    await time.advance(const Duration(seconds: 5));
    expect(c.current.value, isNull);
    expect(backend.reports.last, ('b', 'dismiss', null));
  });

  test(
    'once: an impression the server knows about is not shown again',
    () async {
      backend.responses = [
        ok([
          wireMessage(
            'a',
            frequency: {'type': 'once'},
            state: {'shown_count': 1, 'last_shown_at': '2026-11-01T00:00:00Z'},
          ),
        ]),
      ];
      await foreground();
      expect(c.current.value, isNull);
      expect(backend.reports, isEmpty);
    },
  );
}
