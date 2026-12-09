import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import 'client.dart';
import 'in_app/controller.dart';
import 'in_app/in_app_messages.dart';
import 'inbox.dart';
import 'logger.dart';
import 'models.dart';
import 'platform.dart';

/// Pushee for Flutter.
///
/// ```dart
/// await Pushee.init('pk_...');
/// await Pushee.requestPermission();
/// Pushee.onNotificationOpened.listen((n) => openDeepLink(n.data['deep_link']));
/// ```
///
/// The SDK owns push handling: it replaces `firebase_messaging` (do not
/// install both; their Android messaging services and iOS notification
/// delegates conflict).
abstract final class Pushee {
  static final PusheeEventBus _bus = PusheeEventBus();
  static PusheeClient? _client;
  static _LifecycleObserver? _observer;
  static StreamSubscription<PusheeRegistration>? _registrations;
  static InAppController _inAppController = InAppController();
  static PusheeInAppMessages _inApp = PusheeInAppMessages(_inAppController);

  /// In-app messages: triggers, events, pause / resume and the click
  /// listener. Usable before [init] (triggers set early are kept). Render
  /// them with [PusheeInAppMessageHost] in `MaterialApp.builder`.
  static PusheeInAppMessages get inAppMessages => _inApp;

  /// Starts the SDK. Call once, early (before `runApp` is fine). Generates
  /// and stores the device secret on first launch, registers the device on
  /// every launch and whenever the push token changes.
  ///
  /// [appKey] is the project's public app key (`pk_...`). Never pass the
  /// REST key (`sk_...`).
  ///
  /// [identityHashProvider] is asked for a fresh identity hash when the
  /// server says the signed-in user's external id is not verified (for
  /// example after the identity secret was rotated). Fetch it from your own
  /// backend; never compute it in the app.
  ///
  /// [consentRequired] (privacy consent, e.g. GDPR): when true, the SDK
  /// sends nothing and stores nothing it would send (no device secret, no
  /// registration, no events) until [setConsentGiven] gives consent, on this
  /// or an earlier launch. Meanwhile [login], [logout], [setTags],
  /// [removeTags] and the Live Activity calls are kept in memory and
  /// replayed once consent is given; events are dropped.
  ///
  /// [openLaunchUrl] (default true): a tap on a notification body opens the
  /// push's launch URL ([PusheeNotification.launchUrl]) through the system,
  /// http(s) in the browser or the app that claims it, other schemes as a
  /// deep link. Unsafe URLs (`javascript:`, `data:`, `file:`, ...) are never
  /// opened. Pass false to handle it yourself in [onNotificationOpened].
  static Future<void> init(
    String appKey, {
    PusheeIdentityHashProvider? identityHashProvider,
    PusheeApnsEnvironment? apnsEnvironment,
    PusheeLogLevel logLevel = PusheeLogLevel.warning,
    PusheeLogHandler? onLog,
    bool consentRequired = false,
    bool openLaunchUrl = true,
    @visibleForTesting http.Client? httpClient,
    @visibleForTesting PusheePlatform? platform,
  }) async {
    if (_client != null) {
      _client!.log.warning('Pushee.init was called twice; ignoring.');
      return;
    }
    WidgetsFlutterBinding.ensureInitialized();
    final client = PusheeClient(
      appKey: appKey,
      platform: platform ?? PusheePlatform.instance,
      httpClient: httpClient,
      logger: PusheeLogger(level: logLevel, handler: onLog),
      events: _bus,
      identityHashProvider: identityHashProvider,
      apnsEnvironment: apnsEnvironment,
      consentRequired: consentRequired,
      openLaunchUrl: openLaunchUrl,
    );
    _client = client;
    final inApp = _inAppController;
    _observer = _LifecycleObserver(client, inApp);
    WidgetsBinding.instance.addObserver(_observer!);
    _registrations = _bus.registered.stream.listen(
      (_) => unawaited(inApp.onRegistered()),
    );
    await client.start();
    await inApp.attach(ClientInAppBackend(client));
    // The app is already in the foreground: that is the first session.
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      inApp.lifecycleChanged(AppLifecycleState.resumed);
    }
  }

  /// Shows the system permission prompt (iOS; Android 13+
  /// `POST_NOTIFICATIONS`). Returns whether notifications are enabled.
  /// The device is registered either way; without permission it reports
  /// `notifications_enabled: false` and is skipped by sends.
  static Future<bool> requestPermission() => _require().requestPermission();

  /// Whether the OS lets this app show notifications, without prompting
  /// (iOS: authorized, provisional or ephemeral; Android: notifications
  /// enabled and, on 13+, `POST_NOTIFICATIONS` granted).
  static Future<bool> hasPermission() => _require().hasPermission();

  /// Records the user's privacy consent (persisted). Only has an effect when
  /// [init] was called with `consentRequired: true`. Giving consent starts
  /// the normal registration and replays the calls made meanwhile. Revoking
  /// it stops every further request from the SDK; it does not delete
  /// anything on the server (there is no device-side delete; have your
  /// backend call `DELETE /api/v1/subscribers/{id}` for erasure). The local
  /// device secret is kept, so consent given again resumes as the same
  /// device.
  static Future<void> setConsentGiven(bool given) =>
      _require().setConsentGiven(given);

  /// The user-level push opt-out (persisted, default true). While false the
  /// device stays registered (identity, tags) with
  /// `notifications_enabled: false`, so sends skip it. A change registers
  /// again at once.
  static Future<void> setPushEnabled(bool enabled) =>
      _require().setPushEnabled(enabled);

  /// The value last passed to [setPushEnabled] (true if never set).
  static bool get pushEnabled => _require().pushEnabled;

  /// Decides whether a push that arrives while the app is in the foreground
  /// is shown. Return false to hide it. The native layer waits about 3
  /// seconds for the answer and shows the push on timeout, error or when no
  /// handler is set (or Flutter is not running). `received` is reported and
  /// [onNotificationReceived] fires either way. Null removes the handler.
  static void setForegroundPresentationHandler(
    PusheePresentationHandler? handler,
  ) => _require().presentationHandler = handler;

  /// Sets the external id (your user id) after your app's login. Pass the
  /// [identityHash] your backend computed (HMAC-SHA256 of [externalId] with
  /// the project's identity secret) when the project uses identity
  /// verification.
  static Future<void> login(String externalId, {String? identityHash}) =>
      _require().login(externalId, identityHash: identityHash);

  /// Clears the external id. The device stays registered and keeps its
  /// secret. Pass user-specific tag keys in [removeTags] to remove them too.
  static Future<void> logout({Iterable<String> removeTags = const []}) =>
      _require().logout(removeTags: removeTags);

  /// Adds or changes tags (merge). Values: String (at most 256 characters),
  /// num, bool; null removes the tag. At most 100 tags per device.
  static Future<void> setTags(Map<String, Object?> tags) =>
      _require().setTags(tags);

  /// Removes tags.
  static Future<void> removeTags(Iterable<String> keys) =>
      _require().setTags({for (final key in keys) key: null});

  /// iOS Live Activities: registers the update token of a running activity
  /// (`activity.pushTokenUpdates`, as lowercase hex) under [activityId], so
  /// your backend can update and end it by that id. [activityType] is the
  /// Swift name of its `ActivityAttributes` struct. Queued and retried like
  /// tags. Throws [ArgumentError] for an invalid id
  /// (`[A-Za-z0-9._:-]{1,128}`), type (`[A-Za-z_][A-Za-z0-9_.]{0,127}`) or
  /// token (16 to 400 hex characters), and
  /// [PusheeUnsupportedPlatformException] on Android.
  static Future<void> enterLiveActivity(
    String activityId,
    String activityType,
    String token,
  ) => _require().enterLiveActivity(activityId, activityType, token);

  /// iOS Live Activities: removes this device's token for [activityId] (call
  /// it when the activity ended).
  static Future<void> exitLiveActivity(String activityId) =>
      _require().exitLiveActivity(activityId);

  /// iOS 17.2+: registers the push-to-start token of [activityType]
  /// (`Activity<T>.pushToStartTokenUpdates`, as lowercase hex), so your
  /// backend can start an activity of that type with a push.
  static Future<void> setPushToStartToken(String activityType, String token) =>
      _require().setPushToStartToken(activityType, token);

  /// iOS Live Activities: removes the push-to-start token of [activityType].
  static Future<void> removePushToStartToken(String activityType) =>
      _require().removePushToStartToken(activityType);

  /// iOS 16.1+: observes ActivityKit for the default
  /// `PusheeLiveActivityAttributes` type: registers its push-to-start token
  /// (iOS 17.2+) and the update token of each activity that carries a Pushee
  /// activity id (`pushee.activity_id`, e.g. started by a push), and removes
  /// them when they end. Throws [PusheeUnsupportedPlatformException] on
  /// Android and before iOS 16.1.
  static Future<void> setupDefaultLiveActivities() =>
      _require().setupDefaultLiveActivities();

  /// Reports an event for a Pushee notification. `received` (in the
  /// foreground) and `clicked` (taps, with the action id) are reported
  /// automatically; use this for anything else, e.g. `opened`.
  ///
  /// (Was `trackEvent(notificationId, type)` in 0.1.0; [trackEvent] now
  /// tracks custom app events.)
  static Future<void> trackNotificationEvent(
    String notificationId,
    PusheeEventType type, {
    String? action,
  }) => _require().trackNotificationEvent(notificationId, type, action: action);

  /// Tracks a custom app event, e.g. `Pushee.trackEvent('purchase', properties:
  /// {'sku': 'A-1'}, value: 9.99)`.
  ///
  /// [name]: 1 to 64 characters from `[A-Za-z0-9_.:-]`, case sensitive, not
  /// starting with `pushee_`. [properties]: at most 20 keys (same charset),
  /// values a String (at most 256 characters), num, bool or null; no lists
  /// or maps. [value]: a finite number between -1e9 and 1e9. An invalid
  /// event throws [ArgumentError] and is not queued.
  ///
  /// Events are queued (persisted, at most 200, dropped after 24 hours) and
  /// sent in batches of up to 50 once the device is registered. An event
  /// tracked within 24 hours after the user opened a Pushee notification
  /// carries that notification's id, so the dashboard can attribute it.
  /// Without privacy consent (see [init]) events are dropped.
  static Future<void> trackEvent(
    String name, {
    Map<String, Object?>? properties,
    num? value,
  }) => _require().trackEvent(name, properties: properties, value: value);

  /// Notifications that arrived while the app was in the foreground (iOS and
  /// Android) or that the Android layer displayed, and silent pushes
  /// ([PusheeNotification.silent]; iOS needs the Background Modes > Remote
  /// notifications capability for those).
  static Stream<PusheeNotification> get onNotificationReceived =>
      _bus.received.stream;

  /// Notifications the user tapped ([PusheeNotification.actionId] is set
  /// when an action button was used), including the tap that launched the
  /// app. Events are kept until the first listener subscribes.
  static Stream<PusheeNotification> get onNotificationOpened =>
      _bus.opened.stream;

  /// iOS: sets the app icon badge to [count] and stores it as the count the
  /// Notification Service Extension adds `badge_increment` pushes to (shared
  /// through the App Group named by `PusheeAppGroup` in both Info.plists).
  /// Call `setBadgeCount(0)` when the user has seen what the badge counted.
  /// Android: does nothing (launchers count notifications themselves).
  static Future<void> setBadgeCount(int count) =>
      _require().setBadgeCount(count);

  /// Where background action buttons post. A push action with a `path`
  /// (`{"id": "approve", "title": "Approve", "path": "/orders/1/approve"}`)
  /// is sent as `POST [baseUrl]` + path with [headers] (for example your
  /// user's `Authorization`) by the native layer, without opening the app,
  /// once the device is unlocked. Success removes the notification; a
  /// failure shows it again. The push carries only the path, never the
  /// credential. Pass null on sign-out. iOS: register the push's category
  /// with actions without `.foreground`. Android 12+ (older versions open
  /// the app as before).
  static Future<void> setActionEndpoint(
    Uri? baseUrl, {
    Map<String, String> headers = const {},
  }) => _require().setActionEndpoint(baseUrl, headers: headers);

  /// Successful registrations (each launch, each token change).
  static Stream<PusheeRegistration> get onRegistered => _bus.registered.stream;

  /// The Message Center (inbox) of this device, or of the signed-in user
  /// when their external id is identity-verified (then all their devices
  /// share it). Created on first use; from then on its unread count is
  /// refreshed when the app resumes and when a push arrives.
  ///
  /// ```dart
  /// final page = await Pushee.inbox.list(limit: 20);
  /// await Pushee.inbox.markRead(page.messages.first.id);
  /// ValueListenableBuilder(
  ///   valueListenable: Pushee.inbox.unreadCountListenable,
  ///   builder: (context, count, _) => Badge.count(count: count),
  /// );
  /// ```
  ///
  /// The `PusheeInbox` widget is a ready-made list on top of it.
  static PusheeInboxController get inbox => _require().inbox;

  /// The subscriber id, once the device is registered. Your backend can use
  /// it to target this device with `subscriber_ids`.
  static String? get subscriberId => _client?.subscriberId;

  static PusheeClient _require() {
    final client = _client;
    if (client == null) {
      throw StateError('Call Pushee.init(appKey) first.');
    }
    return client;
  }

  @visibleForTesting
  static Future<void> debugReset() async {
    final observer = _observer;
    if (observer != null) WidgetsBinding.instance.removeObserver(observer);
    _observer = null;
    await _registrations?.cancel();
    _registrations = null;
    _inAppController.detach();
    _inAppController = InAppController();
    _inApp = PusheeInAppMessages(_inAppController);
    await _client?.dispose();
    _client = null;
  }

  @visibleForTesting
  static PusheeClient? get debugClient => _client;
}

class _LifecycleObserver with WidgetsBindingObserver {
  _LifecycleObserver(this.client, this.inApp);

  final PusheeClient client;
  final InAppController inApp;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(client.onForeground());
    inApp.lifecycleChanged(state);
  }
}
