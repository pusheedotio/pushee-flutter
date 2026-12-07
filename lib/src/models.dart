import 'dart:async';
import 'dart:convert';

/// An action button of a push (`{id, title}`, at most 3 per push).
class PusheeAction {
  const PusheeAction({required this.id, required this.title});

  final String id;
  final String title;

  @override
  bool operator ==(Object other) =>
      other is PusheeAction && other.id == id && other.title == title;

  @override
  int get hashCode => Object.hash(id, title);

  @override
  String toString() => 'PusheeAction($id, $title)';
}

/// A push notification as the SDK saw it.
///
/// [id] is the Pushee notification id (`pushee.id` on iOS, `pushee_id` on
/// Android). It is null for pushes that were not sent by Pushee.
class PusheeNotification {
  const PusheeNotification({
    required this.id,
    this.title,
    this.body,
    this.imageUrl,
    this.data = const {},
    this.actions = const [],
    this.actionId,
    this.launchUrl,
    this.silent = false,
  });

  /// The Pushee notification id, the value reported in events.
  final String? id;
  final String? title;
  final String? body;
  final String? imageUrl;

  /// The customer's `data` keys (always strings on the wire).
  final Map<String, String> data;
  final List<PusheeAction> actions;

  /// The id of the action button that was tapped, for opened notifications.
  /// Null when the notification itself was tapped.
  final String? actionId;

  /// The push's launch URL (`pushee.url` on iOS, `pushee_url` on Android),
  /// as sent. A tap on the notification body opens it unless
  /// `Pushee.init(openLaunchUrl: false)`. On Android it also stays in
  /// [data] as `pushee_url`.
  final String? launchUrl;

  /// True for a silent (background) push: nothing was shown, only [data] is
  /// handed to the app (iOS: `aps` holds only `content-available`; Android:
  /// `pushee_silent: "true"`).
  final bool silent;

  PusheeNotification withActionId(String? actionId) => PusheeNotification(
    id: id,
    title: title,
    body: body,
    imageUrl: imageUrl,
    data: data,
    actions: actions,
    actionId: actionId,
    launchUrl: launchUrl,
    silent: silent,
  );

  /// Parses an APNs `userInfo` dictionary (see the iOS payload in
  /// docs/sdk-contract.md).
  static PusheeNotification fromApns(Map<Object?, Object?> userInfo) {
    final aps = _map(userInfo['aps']);
    final alert = aps['alert'];
    String? title;
    String? body;
    if (alert is Map) {
      title = _string(alert['title']);
      body = _string(alert['body']);
    } else if (alert is String) {
      body = alert;
    }
    final pushee = _map(userInfo['pushee']);
    final data = <String, String>{};
    userInfo.forEach((key, value) {
      if (key is! String || key == 'aps' || key.startsWith('pushee')) return;
      if (value == null) return;
      data[key] = value is String ? value : jsonEncode(value);
    });
    final contentAvailable = aps['content-available'];
    return PusheeNotification(
      id: _string(pushee['id']),
      title: title,
      body: body,
      imageUrl: _string(pushee['image']),
      data: data,
      actions: _actions(pushee['actions']),
      launchUrl: _string(pushee['url']),
      silent:
          alert == null && (contentAvailable == 1 || contentAvailable == true),
    );
  }

  /// Parses an FCM message as the Android layer hands it over:
  /// `{data: {...}, title?, body?, image?}` (see the Android payload in
  /// docs/sdk-contract.md). `data` may also be the extras of a launch intent,
  /// which carry FCM's own keys; those are dropped.
  static PusheeNotification fromFcm(Map<Object?, Object?> message) {
    final raw = _map(message['data']);
    final data = <String, String>{};
    String? actionsJson;
    String? id;
    String? image;
    String? url;
    var silent = false;
    raw.forEach((key, value) {
      if (key is! String || value == null) return;
      final v = value is String ? value : value.toString();
      switch (key) {
        case 'pushee_id':
          id = v;
        case 'pushee_actions':
          actionsJson = v;
        case 'pushee_image':
          image = v;
        case 'pushee_url':
          // Kept in data as well (apps that read it there keep working).
          url = v;
          data[key] = v;
        case 'pushee_silent':
          silent = v == 'true';
        default:
          if (_isFcmInternalKey(key)) return;
          data[key] = v;
      }
    });
    List<PusheeAction> actions = const [];
    if (actionsJson != null) {
      try {
        actions = _actions(jsonDecode(actionsJson!));
      } on FormatException {
        actions = const [];
      }
    }
    return PusheeNotification(
      id: id,
      title: _string(message['title']),
      body: _string(message['body']),
      imageUrl: image ?? _string(message['image']),
      data: data,
      actions: actions,
      launchUrl: _string(url),
      silent: silent,
    );
  }

  static bool _isFcmInternalKey(String key) =>
      key.startsWith('pushee') ||
      key.startsWith('google.') ||
      key.startsWith('gcm.') ||
      key.startsWith('dev.pushee.') ||
      key == 'from' ||
      key == 'message_type' ||
      key == 'collapse_key' ||
      key == 'notification';

  static Map<Object?, Object?> _map(Object? value) =>
      value is Map ? value.cast<Object?, Object?>() : const {};

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  static List<PusheeAction> _actions(Object? value) {
    if (value is! List) return const [];
    final result = <PusheeAction>[];
    for (final item in value) {
      if (item is Map) {
        final id = _string(item['id']);
        final title = _string(item['title']);
        if (id != null && title != null) {
          result.add(PusheeAction(id: id, title: title));
        }
      }
    }
    return List.unmodifiable(result);
  }

  @override
  String toString() =>
      'PusheeNotification(id: $id, title: $title, actionId: $actionId, '
      'silent: $silent)';
}

/// Event types accepted by `POST /api/v1/sdk/events`.
enum PusheeEventType {
  received('received'),
  opened('opened'),
  clicked('clicked');

  const PusheeEventType(this.wireName);
  final String wireName;
}

/// The device's identity verification state from the registration answer.
class PusheeIdentityState {
  const PusheeIdentityState({required this.required, required this.verified});

  final bool required;
  final bool verified;
}

/// The result of a successful registration.
class PusheeRegistration {
  const PusheeRegistration({
    required this.subscriberId,
    required this.identity,
    required this.created,
  });

  final String subscriberId;
  final PusheeIdentityState identity;

  /// True when the server created a new subscriber (201).
  final bool created;
}

/// `apns_environment` of an iOS build.
enum PusheeApnsEnvironment {
  production('production'),
  sandbox('sandbox');

  const PusheeApnsEnvironment(this.wireName);
  final String wireName;

  static PusheeApnsEnvironment? parse(Object? value) => switch (value) {
    'production' => production,
    'sandbox' => sandbox,
    _ => null,
  };
}

/// Log levels of the SDK. Messages never contain the device secret, the
/// push token, the app key or an identity hash.
enum PusheeLogLevel { debug, info, warning, error, none }

typedef PusheeLogHandler = void Function(PusheeLogLevel level, String message);

/// Called when the SDK needs a fresh identity hash for [externalId] from the
/// app's own backend (for example after the project's identity secret was
/// rotated). Return null when no hash is available.
typedef PusheeIdentityHashProvider =
    Future<String?> Function(String externalId);

/// Decides whether a notification that arrived while the app is in the
/// foreground is shown. Return false to hide it (for example because the
/// app already shows the same content live). `received` is reported and
/// `Pushee.onNotificationReceived` fires either way.
typedef PusheePresentationHandler =
    FutureOr<bool> Function(PusheeNotification notification);
