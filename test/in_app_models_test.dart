// Lenient decoding of `GET .../in-app-messages` (docs/sdk-contract.md,
// In-app messages): unknown kinds skip the message, never the list.
import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/src/in_app/models.dart';

/// The contract example message.
Map<String, Object?> contractMessage({String id = 'msg_1'}) => {
  'id': id,
  'priority': 10,
  'triggers': [
    {'type': 'session_start'},
    {'type': 'trigger', 'key': 'level', 'op': 'gt', 'value': 4},
  ],
  'frequency': {'type': 'interval', 'hours': 24, 'max_times': 3},
  'starts_at': null,
  'ends_at': null,
  'content': {
    'layout': 'modal',
    'title': 'Jetzt Pro',
    'body': 'Unbegrenzte Projekte.',
    'image_url': 'https://cdn.example.com/pro.png',
    'colors': {
      'background': '#FFFFFF',
      'text': '#111827',
      'button_background': '#4F46E5',
      'button_text': '#FFFFFF',
      'overlay': '#00000080',
    },
    'dark_colors': null,
    'buttons': [
      {
        'id': 'upgrade',
        'label': 'Upgrade',
        'style': 'primary',
        'action': {'type': 'deep_link', 'url': 'myapp://upgrade'},
      },
      {
        'id': 'later',
        'label': 'Später',
        'style': 'secondary',
        'action': {'type': 'dismiss'},
      },
    ],
    'close_button': true,
    'dismiss_after_seconds': null,
  },
  'state': {'shown_count': 1, 'last_shown_at': '2026-11-01T10:00:00Z'},
};

Map<String, Object?> withContent(Map<String, Object?> patch) {
  final message = contractMessage();
  message['content'] = {...message['content'] as Map, ...patch};
  return message;
}

void main() {
  test('the contract example decodes completely', () {
    final m = PusheeInAppMessage.fromJson(contractMessage())!;
    expect(m.id, 'msg_1');
    expect(m.priority, 10);
    expect(m.conditions, hasLength(2));
    expect(m.conditions[0], isA<SessionStartCondition>());
    final trigger = m.conditions[1] as TriggerCondition;
    expect(
      (trigger.key, trigger.op, trigger.value),
      ('level', InAppTriggerOp.gt, 4),
    );
    expect(m.frequency.type, InAppFrequencyType.interval);
    expect(m.frequency.interval, const Duration(hours: 24));
    expect(m.frequency.maxTimes, 3);
    expect(m.content.layout, PusheeInAppLayout.modal);
    expect(m.content.title, 'Jetzt Pro');
    expect(m.content.imageUrl, Uri.parse('https://cdn.example.com/pro.png'));
    expect(m.content.colors.overlay, const Color(0x80000000));
    expect(m.content.colors.text, const Color(0xFF111827));
    expect(m.content.darkColors, isNull);
    expect(m.content.colorsFor(dark: true), same(m.content.colors));
    expect(m.content.buttons.map((b) => b.id), ['upgrade', 'later']);
    expect(m.content.buttons[0].action.type, PusheeInAppActionType.deepLink);
    expect(m.content.buttons[0].action.url, Uri.parse('myapp://upgrade'));
    expect(m.content.buttons[1].primary, isFalse);
    expect(m.content.closeButton, isTrue);
    expect(m.serverState.count, 1);
    expect(m.serverState.lastShownAt, DateTime.utc(2026, 11, 1, 10));
  });

  test(
    'unknown layout, trigger, frequency or action skip only that message',
    () {
      final unknownTrigger = contractMessage(id: 'b')
        ..['triggers'] = [
          {'type': 'geofence'},
        ];
      final unknownFrequency = contractMessage(id: 'c')
        ..['frequency'] = {'type': 'weekly'};
      final unknownAction = withContent({
        'buttons': [
          {
            'id': 'x',
            'label': 'X',
            'action': {'type': 'share'},
          },
        ],
      })..['id'] = 'd';
      final list = PusheeInAppMessage.decodeList({
        'messages': [
          withContent({'layout': 'carousel'})..['id'] = 'a',
          unknownTrigger,
          unknownFrequency,
          unknownAction,
          'garbage',
          contractMessage(id: 'ok'),
        ],
      });
      expect(list.map((m) => m.id), ['ok']);
    },
  );

  test('malformed bodies decode to an empty list', () {
    expect(PusheeInAppMessage.decodeList(null), isEmpty);
    expect(PusheeInAppMessage.decodeList({'messages': 'x'}), isEmpty);
    expect(PusheeInAppMessage.decodeList([contractMessage()]), hasLength(1));
  });

  test('dangerous or wrong URLs are not displayable; images must be https', () {
    for (final action in [
      {'type': 'deep_link', 'url': 'javascript:alert(1)'},
      {'type': 'deep_link', 'url': 'file:///etc/passwd'},
      {'type': 'open_url', 'url': 'myapp://x'},
      {'type': 'open_url'},
    ]) {
      final m = withContent({
        'buttons': [
          {'id': 'b', 'label': 'B', 'action': action},
        ],
      });
      expect(PusheeInAppMessage.fromJson(m), isNull, reason: '$action');
    }
    final http = PusheeInAppMessage.fromJson(
      withContent({'image_url': 'http://cdn.example.com/a.png'}),
    )!;
    expect(http.content.imageUrl, isNull);
    // Neither title, body nor a usable image: nothing to show.
    expect(
      PusheeInAppMessage.fromJson(
        withContent({'title': null, 'body': '', 'image_url': 'http://x/a.png'}),
      ),
      isNull,
    );
  });

  test('colors: #RRGGBBAA, bad values fall back to defaults; dark colors', () {
    final m = PusheeInAppMessage.fromJson(
      withContent({
        'colors': {'background': '#10203040', 'text': 'red'},
        'dark_colors': {'background': '#000000'},
      }),
    )!;
    expect(m.content.colors.background, const Color(0x40102030));
    expect(m.content.colors.text, PusheeInAppColors.defaults.text);
    expect(m.content.colorsFor(dark: true).background, const Color(0xFF000000));
    expect(
      m.content.colorsFor(dark: true).buttonBackground,
      PusheeInAppColors.defaults.buttonBackground,
    );
  });

  test('set_tag, track_event, open_url and request_push_permission', () {
    final m = PusheeInAppMessage.fromJson(
      withContent({
        'layout': 'banner_top',
        'dismiss_after_seconds': 5,
        'buttons': [
          {
            'id': 'a',
            'label': 'A',
            'action': {'type': 'set_tag', 'key': 'plan', 'value': 'pro'},
          },
          {
            'id': 'b',
            'label': 'B',
            'action': {'type': 'track_event', 'name': 'promo_seen'},
          },
          {
            'id': 'c',
            'label': 'C',
            'action': {'type': 'open_url', 'url': 'https://example.com'},
          },
        ],
      }),
    )!;
    final actions = m.content.buttons.map((b) => b.action).toList();
    expect((actions[0].key, actions[0].value), ('plan', 'pro'));
    expect(actions[1].name, 'promo_seen');
    expect(actions[2].url, Uri.parse('https://example.com'));
    expect(m.content.layout.isBanner, isTrue);
    expect(m.content.dismissAfter, const Duration(seconds: 5));
    expect(
      PusheeInAppAction.fromJson({'type': 'request_push_permission'})!.type,
      PusheeInAppActionType.requestPushPermission,
    );
  });

  test('frequency shapes', () {
    expect(
      InAppFrequency.fromJson({'type': 'once'})!.type,
      InAppFrequencyType.once,
    );
    expect(
      InAppFrequency.fromJson({
        'type': 'every_session',
        'max_times': 2,
      })!.maxTimes,
      2,
    );
    expect(InAppFrequency.fromJson({'type': 'interval'}), isNull);
  });
}
