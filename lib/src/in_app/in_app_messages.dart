import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../api.dart';
import '../client.dart';
import '../logger.dart';
import '../pushee.dart';
import 'controller.dart';
import 'models.dart';
import 'views.dart';

final _namePattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');

/// In-app messages: modals, banners, full-screen and card messages shown
/// inside the running app, configured in the Pushee dashboard. Use it
/// through `Pushee.inAppMessages` and render them with
/// [PusheeInAppMessageHost].
///
/// The SDK fetches the active messages when a session starts (the first
/// foreground of the process, or a foreground after at least 30 minutes in
/// the background) and decides on the device when to show one: triggers,
/// frequency, schedule and priority (docs/in-app-messages.md).
class PusheeInAppMessages {
  /// Apps use `Pushee.inAppMessages`; this is for the SDK and its tests.
  PusheeInAppMessages(InAppController controller) : _controller = controller;

  final InAppController _controller;

  /// Sets a local trigger (memory only, cleared when the app process ends).
  /// Messages with `trigger` conditions on [key] are evaluated at once.
  /// [key]: 1 to 64 characters of `[A-Za-z0-9_.:-]`. [value]: a String (at
  /// most 256 characters), num or bool.
  void addTrigger(String key, Object value) {
    _checkName(key, 'key');
    if (value is String) {
      if (value.length > 256) {
        throw ArgumentError.value(value, 'value', 'at most 256 characters');
      }
    } else if (value is num) {
      if (!value.isFinite) {
        throw ArgumentError.value(value, 'value', 'must be finite');
      }
    } else if (value is! bool) {
      throw ArgumentError.value(
        value,
        'value',
        'must be a String, num or bool',
      );
    }
    _controller.addTrigger(key, value);
  }

  void removeTrigger(String key) => _controller.removeTrigger(key);

  void clearTriggers() => _controller.clearTriggers();

  /// The current local triggers.
  Map<String, Object> get triggers => _controller.triggers;

  /// Reports an app event for `event` triggers. Local only: nothing is
  /// sent. [name]: 1 to 64 characters of `[A-Za-z0-9_.:-]`, case sensitive.
  Future<void> triggerEvent(String name) {
    _checkName(name, 'name');
    return _controller.triggerEvent(name);
  }

  /// While paused nothing is shown; evaluations are skipped, not queued. A
  /// message already on screen stays.
  void pause() => _controller.pause();

  /// Ends [pause] and evaluates the messages whose conditions hold now.
  void resume() => _controller.resume();

  bool get isPaused => _controller.isPaused;

  /// Called for every button tap, before the SDK performs the button's
  /// action. Null removes it.
  void setClickListener(PusheeInAppClickListener? listener) =>
      _controller.clickListener = listener;

  /// Handles `deep_link` buttons inside the app (for example with your
  /// router). Return true when handled. Without a handler, or when it
  /// returns false, the URL goes to the OS, which routes the app's own
  /// schemes and universal / app links back to the app.
  void setDeepLinkHandler(PusheeDeepLinkHandler? handler) =>
      _controller.deepLinkHandler = handler;

  /// The message on screen, if any.
  ValueListenable<PusheeInAppMessage?> get current => _controller.current;

  static void _checkName(String value, String name) {
    if (!_namePattern.hasMatch(value)) {
      throw ArgumentError.value(
        value,
        name,
        'must be 1 to 64 characters from [A-Za-z0-9_.:-]',
      );
    }
  }
}

/// Shows Pushee in-app messages above [child]. Put it in `MaterialApp`'s
/// `builder`, so it covers every route:
///
/// ```dart
/// MaterialApp(
///   builder: (context, child) => PusheeInAppMessageHost(child: child!),
/// )
/// ```
///
/// Without a host, in-app messages are never shown (and never counted).
class PusheeInAppMessageHost extends StatefulWidget {
  const PusheeInAppMessageHost({super.key, required this.child, this.messages});

  final Widget child;

  /// Defaults to `Pushee.inAppMessages`.
  final PusheeInAppMessages? messages;

  @override
  State<PusheeInAppMessageHost> createState() => _PusheeInAppMessageHostState();
}

class _PusheeInAppMessageHostState extends State<PusheeInAppMessageHost> {
  InAppController get _controller =>
      (widget.messages ?? Pushee.inAppMessages)._controller;

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return ValueListenableBuilder<PusheeInAppMessage?>(
      valueListenable: controller.current,
      child: widget.child,
      builder: (context, message, child) => Stack(
        fit: StackFit.passthrough,
        children: [
          child!,
          if (message != null)
            Positioned.fill(
              child: InAppMessageView(
                key: ValueKey(message.id),
                message: message,
                onButton: (button) =>
                    unawaited(controller.buttonTapped(message, button)),
                onDismiss: () => controller.dismiss(message),
              ),
            ),
        ],
      ),
    );
  }
}

/// [InAppBackend] over the SDK core.
class ClientInAppBackend implements InAppBackend {
  ClientInAppBackend(this.client, {String? Function()? language})
    : _language = language ?? _deviceLanguage;

  final PusheeClient client;
  final String? Function() _language;

  static String? _deviceLanguage() {
    final tag = PlatformDispatcher.instance.locale.toLanguageTag();
    return tag.isEmpty || tag == 'und' ? null : tag;
  }

  @override
  PusheeLogger get log => client.log;

  @override
  bool get allowed => client.inAppAllowed;

  @override
  String? get subscriberId => client.subscriberId;

  @override
  Future<ApiResponse?> fetch({String? etag}) =>
      client.fetchInAppMessages(etag: etag, language: _language());

  @override
  Future<void> report(String messageId, String type, {String? buttonId}) =>
      client.trackInAppEvent(messageId, type, buttonId: buttonId);

  @override
  Future<String?> read(String key) => client.readLocal(key);

  @override
  Future<void> write(String key, String value) => client.writeLocal(key, value);

  @override
  Future<bool> openUrl(Uri url) => client.openUrl(url);

  @override
  Future<void> requestPushPermission() => client.requestPermission();

  @override
  Future<void> setTag(String key, Object value) => client.setTags({key: value});
}
