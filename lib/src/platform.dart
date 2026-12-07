import 'dart:async';

import 'package:flutter/services.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// What the native layer knows about the device and the app.
class PusheePlatformInfo {
  const PusheePlatformInfo({
    required this.platform,
    required this.appIdentifier,
    this.apnsEnvironment,
    this.timezone,
    this.language,
    this.country,
    this.appVersion,
    this.osVersion,
    this.deviceModel,
    this.notificationsEnabled = false,
  });

  factory PusheePlatformInfo.fromMap(Map<Object?, Object?> map) =>
      PusheePlatformInfo(
        platform: map['platform'] as String,
        appIdentifier: map['appIdentifier'] as String,
        apnsEnvironment: map['apnsEnvironment'] as String?,
        timezone: map['timezone'] as String?,
        language: map['language'] as String?,
        country: map['country'] as String?,
        appVersion: map['appVersion'] as String?,
        osVersion: map['osVersion'] as String?,
        deviceModel: map['deviceModel'] as String?,
        notificationsEnabled: map['notificationsEnabled'] as bool? ?? false,
      );

  /// `ios` or `android`.
  final String platform;

  /// Bundle id (iOS) or application id (Android).
  final String appIdentifier;

  /// `sandbox` or `production` (iOS only), detected from the provisioning
  /// profile.
  final String? apnsEnvironment;
  final String? timezone;
  final String? language;
  final String? country;

  /// The host app's version (iOS `CFBundleShortVersionString`, Android
  /// `versionName`).
  final String? appVersion;

  /// The OS version (iOS `UIDevice.systemVersion`, Android
  /// `Build.VERSION.RELEASE`).
  final String? osVersion;

  /// The device model (iOS machine identifier such as `iPhone15,2`, Android
  /// `Build.MODEL`).
  final String? deviceModel;
  final bool notificationsEnabled;
}

/// Thrown by the native layer when Firebase is not configured on Android
/// (missing `google-services.json`).
class PusheeConfigurationException implements Exception {
  const PusheeConfigurationException(this.message);
  final String message;

  @override
  String toString() => 'PusheeConfigurationException: $message';
}

/// Thrown when a feature is not available on this platform or OS version,
/// for example Live Activities on Android or before iOS 16.1.
class PusheeUnsupportedPlatformException implements Exception {
  const PusheeUnsupportedPlatformException(this.message);

  /// The error code the native layers use for it.
  static const code = 'unsupported_platform';

  final String message;

  @override
  String toString() => 'PusheeUnsupportedPlatformException: $message';
}

/// The native side of the plugin. The Dart layer owns all HTTP traffic; the
/// native layers own the push token, the permission prompt, showing
/// notifications, secure storage and reporting notification events.
abstract class PusheePlatform extends PlatformInterface {
  PusheePlatform() : super(token: _token);

  static final Object _token = Object();

  static PusheePlatform _instance = MethodChannelPushee();

  static PusheePlatform get instance => _instance;

  static set instance(PusheePlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  /// Installs the notification delegate (iOS), creates the notification
  /// channel (Android), starts token registration and returns device info.
  Future<PusheePlatformInfo> initialize();

  /// The current push token: the APNs device token as hex on iOS, the FCM
  /// registration token on Android. Null while none is known yet (iOS
  /// delivers it asynchronously as a `token` event).
  Future<String?> getToken();

  /// Android: deletes the FCM token and returns a new one. iOS cannot force a
  /// new APNs token and returns null.
  Future<String?> rotateToken();

  /// Shows the system permission prompt. Returns the resulting
  /// `notifications_enabled` value.
  Future<bool> requestPermission();

  /// The current `notifications_enabled` value per docs/sdk-contract.md
  /// rule 13.
  Future<bool> notificationsEnabled();

  /// Keychain (iOS, `AfterFirstUnlockThisDeviceOnly`) or Keystore-backed
  /// encrypted storage (Android). Returns false when the write failed.
  Future<bool> secureWrite(String key, String value);
  Future<String?> secureRead(String key);
  Future<void> secureDelete(String key);

  /// Events from the native layer: `{type: token, token}`,
  /// `{type: received, payload}`, `{type: opened, payload, actionId?}`.
  /// The native layer buffers events until this stream is listened to.
  Stream<Map<Object?, Object?>> get events;

  /// iOS 16.1+: observes ActivityKit for `PusheeLiveActivityAttributes` and
  /// reports push-to-start tokens (iOS 17.2+, `{type: pushToStartToken,
  /// activityType, token}`), update tokens of activities that carry a Pushee
  /// activity id (`{type: liveActivityToken, activityId, activityType,
  /// token}`) and their end (`{type: liveActivityEnded, activityId}`) as
  /// [events]. Throws [PusheeUnsupportedPlatformException] elsewhere.
  Future<void> setupDefaultLiveActivities() async =>
      throw const PusheeUnsupportedPlatformException(
        'Live Activities are only available on iOS',
      );

  /// Lets the native layer ask whether to show a notification that arrived
  /// in the foreground (`shouldPresent` with `{payload}`, answered with a
  /// bool). Null removes the handler; the native layer then shows it. The
  /// default implementation does nothing, so the native side always shows.
  void setPresentationHandler(
    Future<bool> Function(Map<Object?, Object?> payload)? handler,
  ) {}

  /// Opens [url] outside Flutter: Android `Intent.ACTION_VIEW`, iOS
  /// `UIApplication.open`. Used by in-app message buttons (`open_url`, and
  /// `deep_link` when the app set no handler). Returns whether something
  /// handled it. The default implementation opens nothing.
  Future<bool> openUrl(Uri url) async => false;

  /// iOS: stores [count] as the badge count shared with the Notification
  /// Service Extension (App Group `PusheeAppGroup`) and sets the app icon
  /// badge. Android: does nothing. The default implementation does nothing.
  Future<void> setBadgeCount(int count) async {}
}

class MethodChannelPushee extends PusheePlatform {
  static const MethodChannel methodChannel = MethodChannel('dev.pushee/pushee');
  static const EventChannel eventChannel = EventChannel(
    'dev.pushee/pushee_events',
  );

  Stream<Map<Object?, Object?>>? _events;

  @override
  Future<PusheePlatformInfo> initialize() async {
    final map = await methodChannel
        .invokeMapMethod<Object?, Object?>('initialize')
        .catchError(_mapError);
    return PusheePlatformInfo.fromMap(map ?? const {});
  }

  @override
  Future<String?> getToken() =>
      methodChannel.invokeMethod<String>('getToken').catchError(_mapError);

  @override
  Future<String?> rotateToken() =>
      methodChannel.invokeMethod<String>('rotateToken').catchError(_mapError);

  @override
  Future<bool> requestPermission() async =>
      await methodChannel.invokeMethod<bool>('requestPermission') ?? false;

  @override
  Future<bool> notificationsEnabled() async =>
      await methodChannel.invokeMethod<bool>('notificationsEnabled') ?? false;

  @override
  Future<bool> secureWrite(String key, String value) async {
    try {
      return await methodChannel.invokeMethod<bool>('secureWrite', {
            'key': key,
            'value': value,
          }) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<String?> secureRead(String key) =>
      methodChannel.invokeMethod<String>('secureRead', {'key': key});

  @override
  Future<void> secureDelete(String key) =>
      methodChannel.invokeMethod<void>('secureDelete', {'key': key});

  @override
  Future<void> setupDefaultLiveActivities() => methodChannel
      .invokeMethod<void>('setupDefaultLiveActivities')
      .catchError(_mapError);

  @override
  Stream<Map<Object?, Object?>> get events => _events ??= eventChannel
      .receiveBroadcastStream()
      .where((event) => event is Map)
      .map((event) => (event as Map).cast<Object?, Object?>());

  @override
  void setPresentationHandler(
    Future<bool> Function(Map<Object?, Object?> payload)? handler,
  ) {
    methodChannel.setMethodCallHandler(
      handler == null
          ? null
          : (call) async {
              if (call.method != 'shouldPresent') {
                throw MissingPluginException(call.method);
              }
              final args = call.arguments;
              final payload = args is Map ? args['payload'] : null;
              if (payload is! Map) return true;
              return handler(payload.cast<Object?, Object?>());
            },
    );
  }

  @override
  Future<bool> openUrl(Uri url) async {
    try {
      return await methodChannel.invokeMethod<bool>('openUrl', {
            'url': url.toString(),
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> setBadgeCount(int count) async {
    try {
      await methodChannel.invokeMethod<void>('setBadgeCount', {'count': count});
    } on MissingPluginException {
      // Older native layer, or a platform without badges.
    }
  }

  static Never _mapError(Object error) {
    if (error is PlatformException && error.code == 'firebase_not_configured') {
      throw PusheeConfigurationException(error.message ?? error.code);
    }
    if (error is PlatformException &&
        error.code == PusheeUnsupportedPlatformException.code) {
      throw PusheeUnsupportedPlatformException(error.message ?? error.code);
    }
    throw error;
  }
}
