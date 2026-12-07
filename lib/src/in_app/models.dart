import 'dart:ui' show Color;

/// The layouts of docs/in-app-messages.md (Content).
enum PusheeInAppLayout {
  modal('modal'),
  bannerTop('banner_top'),
  bannerBottom('banner_bottom'),
  fullscreen('fullscreen'),
  card('card');

  const PusheeInAppLayout(this.wireName);
  final String wireName;

  bool get isBanner => this == bannerTop || this == bannerBottom;

  static PusheeInAppLayout? parse(Object? value) =>
      values.where((l) => l.wireName == value).firstOrNull;
}

enum PusheeInAppActionType {
  dismiss('dismiss'),
  openUrl('open_url'),
  deepLink('deep_link'),
  requestPushPermission('request_push_permission'),
  setTag('set_tag'),
  trackEvent('track_event');

  const PusheeInAppActionType(this.wireName);
  final String wireName;

  static PusheeInAppActionType? parse(Object? value) =>
      values.where((t) => t.wireName == value).firstOrNull;
}

/// What a button does. Every action also closes the message.
class PusheeInAppAction {
  const PusheeInAppAction(
    this.type, {
    this.url,
    this.key,
    this.value,
    this.name,
  });

  final PusheeInAppActionType type;

  /// `open_url` and `deep_link`.
  final Uri? url;

  /// `set_tag`: the tag key and value (String, num or bool).
  final String? key;
  final Object? value;

  /// `track_event`: the event name, reported locally as an `event` trigger.
  final String? name;

  /// Null for an unknown type or a malformed action (the message is then
  /// skipped).
  static PusheeInAppAction? fromJson(Object? json) {
    if (json is! Map) return null;
    final type = PusheeInAppActionType.parse(json['type']);
    switch (type) {
      case null:
        return null;
      case PusheeInAppActionType.dismiss:
      case PusheeInAppActionType.requestPushPermission:
        return PusheeInAppAction(type);
      case PusheeInAppActionType.openUrl:
      case PusheeInAppActionType.deepLink:
        final url = Uri.tryParse('${json['url'] ?? ''}');
        if (url == null || !url.hasScheme) return null;
        const blocked = {'javascript', 'data', 'file'};
        if (blocked.contains(url.scheme.toLowerCase())) return null;
        if (type == PusheeInAppActionType.openUrl &&
            url.scheme != 'https' &&
            url.scheme != 'http') {
          return null;
        }
        return PusheeInAppAction(type, url: url);
      case PusheeInAppActionType.setTag:
        final key = json['key'];
        final value = json['value'];
        if (key is! String ||
            !(value is String || value is num || value is bool)) {
          return null;
        }
        return PusheeInAppAction(type, key: key, value: value);
      case PusheeInAppActionType.trackEvent:
        final name = json['name'];
        if (name is! String || name.isEmpty) return null;
        return PusheeInAppAction(type, name: name);
    }
  }
}

class PusheeInAppButton {
  const PusheeInAppButton({
    required this.id,
    required this.label,
    required this.action,
    this.primary = true,
  });

  final String id;
  final String label;

  /// `style` `primary` (default) or `secondary`.
  final bool primary;
  final PusheeInAppAction action;

  static PusheeInAppButton? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final label = json['label'];
    final action = PusheeInAppAction.fromJson(json['action']);
    if (id is! String || id.isEmpty || label is! String || action == null) {
      return null;
    }
    return PusheeInAppButton(
      id: id,
      label: label,
      primary: json['style'] != 'secondary',
      action: action,
    );
  }
}

/// The five colors of a message. Missing or malformed values get the
/// defaults of docs/in-app-messages.md.
class PusheeInAppColors {
  const PusheeInAppColors({
    this.background = const Color(0xFFFFFFFF),
    this.text = const Color(0xFF111827),
    this.buttonBackground = const Color(0xFF4F46E5),
    this.buttonText = const Color(0xFFFFFFFF),
    this.overlay = const Color(0x80000000),
  });

  final Color background;
  final Color text;
  final Color buttonBackground;
  final Color buttonText;
  final Color overlay;

  static const defaults = PusheeInAppColors();

  static PusheeInAppColors? fromJson(Object? json) {
    if (json is! Map) return null;
    Color pick(String key, Color fallback) => parseHex(json[key]) ?? fallback;
    return PusheeInAppColors(
      background: pick('background', defaults.background),
      text: pick('text', defaults.text),
      buttonBackground: pick('button_background', defaults.buttonBackground),
      buttonText: pick('button_text', defaults.buttonText),
      overlay: pick('overlay', defaults.overlay),
    );
  }

  /// `#RRGGBB` or `#RRGGBBAA`.
  static Color? parseHex(Object? value) {
    if (value is! String) return null;
    final match = RegExp(
      r'^#([0-9a-fA-F]{6})([0-9a-fA-F]{2})?$',
    ).firstMatch(value);
    if (match == null) return null;
    final rgb = int.parse(match.group(1)!, radix: 16);
    final alpha = int.parse(match.group(2) ?? 'FF', radix: 16);
    return Color((alpha << 24) | rgb);
  }
}

class PusheeInAppContent {
  const PusheeInAppContent({
    required this.layout,
    this.title,
    this.body,
    this.imageUrl,
    this.colors = PusheeInAppColors.defaults,
    this.darkColors,
    this.buttons = const [],
    this.closeButton = true,
    this.dismissAfter,
  });

  final PusheeInAppLayout layout;
  final String? title;
  final String? body;

  /// Only `https` images are shown.
  final Uri? imageUrl;
  final PusheeInAppColors colors;

  /// Null: [colors] in dark mode too.
  final PusheeInAppColors? darkColors;
  final List<PusheeInAppButton> buttons;
  final bool closeButton;

  /// Banners close themselves after this time.
  final Duration? dismissAfter;

  PusheeInAppColors colorsFor({required bool dark}) =>
      dark ? (darkColors ?? colors) : colors;

  static PusheeInAppContent? fromJson(Object? json) {
    if (json is! Map) return null;
    final layout = PusheeInAppLayout.parse(json['layout']);
    if (layout == null) return null;
    final buttons = <PusheeInAppButton>[];
    final rawButtons = json['buttons'];
    if (rawButtons is List) {
      for (final raw in rawButtons) {
        final button = PusheeInAppButton.fromJson(raw);
        // An unknown action type makes the whole message not displayable.
        if (button == null) return null;
        buttons.add(button);
      }
    }
    String? text(Object? v) => v is String && v.isNotEmpty ? v : null;
    final image = Uri.tryParse('${json['image_url'] ?? ''}');
    final dismissAfter = json['dismiss_after_seconds'];
    final content = PusheeInAppContent(
      layout: layout,
      title: text(json['title']),
      body: text(json['body']),
      imageUrl:
          image != null && image.scheme == 'https' && image.host.isNotEmpty
          ? image
          : null,
      colors:
          PusheeInAppColors.fromJson(json['colors']) ??
          PusheeInAppColors.defaults,
      darkColors: PusheeInAppColors.fromJson(json['dark_colors']),
      buttons: buttons.take(3).toList(),
      closeButton: json['close_button'] != false,
      dismissAfter: dismissAfter is num && dismissAfter > 0
          ? Duration(milliseconds: (dismissAfter * 1000).round())
          : null,
    );
    if (content.title == null &&
        content.body == null &&
        content.imageUrl == null) {
      return null;
    }
    return content;
  }
}

/// The comparison of a `trigger` condition.
enum InAppTriggerOp { eq, neq, gt, lt, exists }

/// One condition of a message's `triggers` list.
sealed class InAppCondition {
  const InAppCondition();

  /// Null for an unknown type or a malformed condition.
  static InAppCondition? fromJson(Object? json) {
    if (json is! Map) return null;
    switch (json['type']) {
      case 'session_start':
        return const SessionStartCondition();
      case 'event':
        final name = json['name'];
        return name is String && name.isNotEmpty ? EventCondition(name) : null;
      case 'trigger':
        final key = json['key'];
        final op = InAppTriggerOp.values
            .where((o) => o.name == json['op'])
            .firstOrNull;
        final value = json['value'];
        if (key is! String || key.isEmpty || op == null) return null;
        if (op != InAppTriggerOp.exists &&
            !(value is String || value is num || value is bool)) {
          return null;
        }
        return TriggerCondition(key, op, value);
      case 'session_time':
        final seconds = json['seconds'];
        return seconds is num && seconds >= 0
            ? SessionTimeCondition(
                Duration(milliseconds: (seconds * 1000).round()),
              )
            : null;
    }
    return null;
  }
}

/// A moment: true only in the evaluation a session start causes.
class SessionStartCondition extends InAppCondition {
  const SessionStartCondition();
}

/// A moment: true only in the evaluation `triggerEvent(name)` causes.
class EventCondition extends InAppCondition {
  const EventCondition(this.name);
  final String name;
}

/// A state: the local trigger [key] compared with [value].
class TriggerCondition extends InAppCondition {
  const TriggerCondition(this.key, this.op, this.value);
  final String key;
  final InAppTriggerOp op;
  final Object? value;
}

/// A state: at least [elapsed] since the session started.
class SessionTimeCondition extends InAppCondition {
  const SessionTimeCondition(this.elapsed);
  final Duration elapsed;
}

enum InAppFrequencyType { once, everySession, interval }

class InAppFrequency {
  const InAppFrequency(this.type, {this.interval, this.maxTimes});

  final InAppFrequencyType type;

  /// `interval` only.
  final Duration? interval;
  final int? maxTimes;

  static InAppFrequency? fromJson(Object? json) {
    if (json is! Map) return null;
    final maxTimes = json['max_times'];
    final max = maxTimes is num && maxTimes >= 1 ? maxTimes.toInt() : null;
    switch (json['type']) {
      case 'once':
        return const InAppFrequency(InAppFrequencyType.once);
      case 'every_session':
        return InAppFrequency(InAppFrequencyType.everySession, maxTimes: max);
      case 'interval':
        final hours = json['hours'];
        if (hours is! num || hours <= 0) return null;
        return InAppFrequency(
          InAppFrequencyType.interval,
          interval: Duration(minutes: (hours * 60).round()),
          maxTimes: max,
        );
    }
    return null;
  }
}

/// How often a message was shown on this device and when last.
class InAppShownState {
  const InAppShownState({this.count = 0, this.lastShownAt});

  final int count;
  final DateTime? lastShownAt;

  static const none = InAppShownState();

  /// The larger count and the later time (docs/in-app-messages.md, step 3).
  InAppShownState merge(InAppShownState other) {
    final a = lastShownAt;
    final b = other.lastShownAt;
    return InAppShownState(
      count: count > other.count ? count : other.count,
      lastShownAt: a == null ? b : (b == null || a.isAfter(b) ? a : b),
    );
  }

  Map<String, Object?> toJson() => {
    'count': count,
    'last': lastShownAt?.toUtc().toIso8601String(),
  };

  static InAppShownState fromJson(
    Object? json, {
    String countKey = 'count',
    String lastKey = 'last',
  }) {
    if (json is! Map) return none;
    final count = json[countKey];
    final last = json[lastKey];
    return InAppShownState(
      count: count is num && count > 0 ? count.toInt() : 0,
      lastShownAt: last is String ? DateTime.tryParse(last) : null,
    );
  }
}

/// An in-app message as delivered by `GET .../in-app-messages`.
class PusheeInAppMessage {
  const PusheeInAppMessage({
    required this.id,
    required this.content,
    this.priority = 0,
    this.conditions = const [],
    this.frequency = const InAppFrequency(InAppFrequencyType.once),
    this.startsAt,
    this.endsAt,
    this.serverState = InAppShownState.none,
  });

  final String id;
  final int priority;
  final PusheeInAppContent content;
  final List<InAppCondition> conditions;
  final InAppFrequency frequency;
  final DateTime? startsAt;
  final DateTime? endsAt;

  /// What the server knows: impressions this device reported.
  final InAppShownState serverState;

  /// Null when the message is not displayable by this SDK version: an
  /// unknown layout, trigger, frequency or action type, or a malformed
  /// field. Newer servers may add kinds; the rest of the list stays usable.
  static PusheeInAppMessage? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;
    final rawTriggers = json['triggers'];
    if (rawTriggers is! List || rawTriggers.isEmpty) return null;
    final conditions = <InAppCondition>[];
    for (final raw in rawTriggers) {
      final condition = InAppCondition.fromJson(raw);
      if (condition == null) return null;
      conditions.add(condition);
    }
    final frequency = InAppFrequency.fromJson(json['frequency']);
    final content = PusheeInAppContent.fromJson(json['content']);
    if (frequency == null || content == null) return null;
    final priority = json['priority'];
    DateTime? time(Object? v) => v is String ? DateTime.tryParse(v) : null;
    return PusheeInAppMessage(
      id: id,
      priority: priority is num ? priority.toInt() : 0,
      conditions: conditions,
      frequency: frequency,
      startsAt: time(json['starts_at']),
      endsAt: time(json['ends_at']),
      content: content,
      serverState: InAppShownState.fromJson(
        json['state'],
        countKey: 'shown_count',
        lastKey: 'last_shown_at',
      ),
    );
  }

  /// Decodes a `{"messages": [...]}` body (or the bare list), skipping
  /// messages this SDK cannot display.
  static List<PusheeInAppMessage> decodeList(Object? json) {
    final list = json is Map ? json['messages'] : json;
    if (list is! List) return const [];
    return list.map(fromJson).whereType<PusheeInAppMessage>().toList();
  }
}
