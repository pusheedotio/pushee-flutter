import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'api.dart';
import 'in_app/controller.dart' show InAppStorageKeys;
import 'inbox.dart';
import 'logger.dart';
import 'models.dart';
import 'outbox.dart';
import 'platform.dart';
import 'validation.dart';

/// Sent as `sdk_version` (`[0-9A-Za-z.+_-]`, at most 32 characters).
const pusheeSdkVersion = '1.3.0+flutter';

/// Keys in the secure store. The iOS Notification Service Extension helper
/// reads `app_key`, `subscriber_id` and `device_secret` under
/// the same names (see ios/NotificationServiceExtension).
abstract final class StorageKeys {
  static const deviceSecret = 'device_secret';
  static const deviceId = 'device_id';
  static const subscriberId = 'subscriber_id';
  static const externalId = 'external_id';
  static const identityHash = 'identity_hash';
  static const outbox = 'outbox';
  static const registrationBlockedUntil = 'registration_blocked_until';
  static const appKey = 'app_key';

  /// Local only, never sent: `true` / `false` (see [PusheeClient.consentRequired]).
  static const consentGiven = 'consent_given';

  /// Local only: the user-level opt-out, `true` / `false`.
  static const pushEnabled = 'push_enabled';

  /// The last notification open / click the SDK reported, as JSON
  /// `{"id": ..., "at": ISO-8601}`. Attached to custom events within
  /// [PusheeClient.attributionWindow].
  static const lastOpenedNotification = 'last_opened_notification';

  /// Local only, read by the native layer: where background action buttons
  /// post, as JSON `{"base": "https://...", "headers": {...}}` (see
  /// [PusheeClient.setActionEndpoint]).
  static const actionEndpoint = 'action_endpoint';

  /// Local only: the last in-app message list (body, `ETag`, subscriber id).
  static const inAppCache = InAppStorageKeys.cache;

  /// Local only: per in-app message shown count and last shown time.
  static const inAppState = InAppStorageKeys.state;
}

/// A broadcast stream that keeps events (up to [capacity]) while nobody is
/// listening, so a notification tap that launched the app is not lost before
/// the app subscribes.
class BufferedBroadcast<T> {
  BufferedBroadcast({this.capacity = 20}) {
    _controller = StreamController<T>.broadcast(onListen: _flush);
  }

  final int capacity;
  late final StreamController<T> _controller;
  final List<T> _buffer = [];

  Stream<T> get stream => _controller.stream;

  void add(T event) {
    if (_controller.hasListener) {
      _controller.add(event);
    } else {
      _buffer.add(event);
      if (_buffer.length > capacity) _buffer.removeAt(0);
    }
  }

  void _flush() {
    scheduleMicrotask(() {
      while (_buffer.isNotEmpty && _controller.hasListener) {
        _controller.add(_buffer.removeAt(0));
      }
    });
  }
}

/// The streams the app listens to. Exists before `init` so an app can
/// subscribe early.
class PusheeEventBus {
  final received = BufferedBroadcast<PusheeNotification>();
  final opened = BufferedBroadcast<PusheeNotification>();
  final registered = StreamController<PusheeRegistration>.broadcast();
}

/// The SDK core. [Pushee] is a static facade over one instance.
class PusheeClient {
  PusheeClient({
    required String appKey,
    required PusheePlatform platform,
    http.Client? httpClient,
    PusheeLogger? logger,
    PusheeEventBus? events,
    this.identityHashProvider,
    this.apnsEnvironment,
    DateTime Function()? clock,
    Future<void> Function(Duration)? sleep,
    Random? random,
    this.maxAttempts = 8,
    this.eventTtl = const Duration(hours: 1),
    this.opTtl = const Duration(days: 7),
    this.maxOutbox = 200,
    this.customEventTtl = const Duration(hours: 24),
    this.maxCustomEvents = 200,
    this.attributionWindow = const Duration(hours: 24),
    this.consentRequired = false,
    this.presentationTimeout = const Duration(milliseconds: 2500),
    this.openLaunchUrl = true,
  }) : _appKey = appKey,
       _platform = platform,
       _ownsHttpClient = httpClient == null,
       _http = httpClient ?? http.Client(),
       log = logger ?? PusheeLogger(),
       bus = events ?? PusheeEventBus(),
       _now = clock ?? DateTime.now,
       _sleep = sleep ?? ((d) => Future<void>.delayed(d)),
       _random = random,
       _backoff = Backoff(random: random) {
    if (appKey.trim().isEmpty) {
      throw ArgumentError.value(appKey, 'appKey', 'must not be empty');
    }
    if (appKey.startsWith('sk_')) {
      throw ArgumentError(
        'This is a REST key (sk_...). Never ship it in an app; use the '
        "project's public app key (pk_...).",
      );
    }
    _api = PusheeApi(appKey: appKey, client: _http);
    log.sensitive(appKey);
  }

  final String _appKey;
  final PusheePlatform _platform;
  final bool _ownsHttpClient;
  final http.Client _http;
  late final PusheeApi _api;
  final PusheeLogger log;
  final PusheeEventBus bus;
  final PusheeIdentityHashProvider? identityHashProvider;
  final PusheeApnsEnvironment? apnsEnvironment;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _sleep;
  final Random? _random;
  final Backoff _backoff;
  final int maxAttempts;
  final Duration eventTtl;
  final Duration opTtl;
  final int maxOutbox;

  /// Queued custom events older than this are dropped unsent.
  final Duration customEventTtl;

  /// At most this many custom events are queued; the oldest go first.
  final int maxCustomEvents;

  /// Custom events tracked within this time after the last reported open /
  /// click carry that notification id (the server checks it again).
  final Duration attributionWindow;

  /// When true, nothing is sent and nothing that would be sent is stored
  /// until [setConsentGiven] (now or on an earlier launch) gave consent.
  final bool consentRequired;

  /// How long [shouldPresent] waits for the app's handler before showing the
  /// notification anyway. Shorter than the native 3 s timeout, so Dart
  /// answers before the native side gives up.
  final Duration presentationTimeout;

  /// When true (the default), a tap on a notification body opens its launch
  /// URL ([PusheeNotification.launchUrl]) through the system. Action buttons
  /// never open it.
  final bool openLaunchUrl;

  /// Asked whether to show a notification that arrived in the foreground.
  PusheePresentationHandler? presentationHandler;

  PusheePlatformInfo? _info;
  String? _secret;
  String? _deviceId;
  String? _subscriberId;
  String? _token;
  String? _externalId;
  String? _identityHash;
  DateTime? _blockedUntil;
  bool? _lastSentEnabled;
  bool _started = false;
  bool _credentialsReady = false;
  bool _registrationIncomplete = true;
  bool _identifiedThisLaunch = false;
  bool _rotatedTokenThisLaunch = false;
  bool _loggedLimit = false;
  bool _consented = false;
  bool _booted = false;
  bool _pushEnabled = true;
  String? _lastOpenedId;
  DateTime? _lastOpenedAt;

  /// Calls made while consent is missing, replayed once it is given. Memory
  /// only; lost when the app is killed before consent.
  final List<Future<void> Function()> _deferred = [];
  final Set<String> _reportedReceived = {};
  List<OutboxOp> _outbox = [];
  StreamSubscription<Map<Object?, Object?>>? _nativeEvents;

  PusheeInboxController? _inbox;

  Future<bool>? _registration;
  bool _registerAgain = false;
  Future<void>? _drain;
  bool _drainAgain = false;

  String? get subscriberId => _subscriberId;
  bool get isStarted => _started;
  bool get pushEnabled => _pushEnabled;

  /// Whether the SDK may talk to the server (and store what it would send).
  bool get _allowed => !consentRequired || _consented;

  /// Starts the SDK: credentials, native layer, registration. With
  /// [consentRequired] and no stored consent, only listens to the native
  /// layer (taps, foreground pushes) and waits for [setConsentGiven].
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _platform.setPresentationHandler(shouldPresent);
    if (consentRequired) {
      _consented =
          await _platform.secureRead(StorageKeys.consentGiven) == 'true';
    }
    _pushEnabled =
        await _platform.secureRead(StorageKeys.pushEnabled) != 'false';
    if (_allowed) _info = await _platform.initialize();
    _nativeEvents = _platform.events.listen(_onNativeEvent, onError: (_) {});
    if (!_allowed) {
      log.info(
        'Waiting for consent (Pushee.setConsentGiven); nothing is '
        'sent until then.',
      );
      return;
    }
    await _boot();
  }

  /// Everything [start] does once consent is not (or no longer) missing.
  Future<void> _boot() async {
    if (_booted) return;
    _booted = true;
    _info ??= await _platform.initialize();

    _credentialsReady = await _loadOrCreateCredentials();
    if (!_credentialsReady) {
      await _replayDeferred();
      return;
    }

    _subscriberId = await _platform.secureRead(StorageKeys.subscriberId);
    _externalId = await _platform.secureRead(StorageKeys.externalId);
    _identityHash = await _platform.secureRead(StorageKeys.identityHash);
    log.sensitive(_identityHash);
    _blockedUntil = DateTime.tryParse(
      await _platform.secureRead(StorageKeys.registrationBlockedUntil) ?? '',
    );
    _outbox = [
      ...OutboxOp.decodeAll(await _platform.secureRead(StorageKeys.outbox)),
      ..._outbox,
    ];
    await _loadLastOpened();
    // Settings the iOS Notification Service Extension needs. Not fatal.
    await _platform.secureWrite(StorageKeys.appKey, _appKey);
    await _replayDeferred();

    String? token;
    try {
      token = await _platform.getToken();
    } on PusheeConfigurationException catch (e) {
      log.error(
        'Firebase is not configured: ${e.message}. Add the '
        "project's google-services.json and apply the "
        'com.google.gms.google-services Gradle plugin.',
      );
    } catch (e) {
      log.warning('Could not get a push token yet: ${e.runtimeType}');
    }
    if (token != null && token.isNotEmpty) {
      _setToken(token);
      await register();
    } else {
      log.debug(
        'No push token yet; registering when the platform delivers one.',
      );
    }
    _kickDrain();
  }

  Future<bool> _loadOrCreateCredentials() async {
    var secret = await _platform.secureRead(StorageKeys.deviceSecret);
    if (!isValidDeviceSecret(secret)) {
      if (secret != null) {
        log.warning(
          'The stored device secret is malformed; generating a new one.',
        );
      }
      final created = generateDeviceSecret(_random);
      if (!await _persist(StorageKeys.deviceSecret, created)) {
        log.error(
          'Could not store the device secret in secure storage; '
          'not registering. Retrying on the next launch.',
        );
        return false;
      }
      secret = created;
    }
    var deviceId = await _platform.secureRead(StorageKeys.deviceId);
    if (!isValidDeviceId(deviceId)) {
      final created = generateDeviceId(_random);
      if (!await _persist(StorageKeys.deviceId, created)) {
        log.error(
          'Could not store the device id in secure storage; '
          'not registering. Retrying on the next launch.',
        );
        return false;
      }
      deviceId = created;
    }
    _secret = secret;
    _deviceId = deviceId;
    log.sensitive(secret);
    return true;
  }

  /// Writes and reads back, so a secret that exists only in memory is never
  /// sent (docs/sdk-contract.md rule 2).
  Future<bool> _persist(String key, String value) async {
    try {
      if (!await _platform.secureWrite(key, value)) return false;
      return await _platform.secureRead(key) == value;
    } catch (_) {
      return false;
    }
  }

  void _setToken(String token) {
    _token = token.trim();
    log.sensitive(_token);
  }

  // ---------------------------------------------------------------- native

  void _onNativeEvent(Map<Object?, Object?> event) {
    switch (event['type']) {
      case 'token':
        final token = event['token'];
        if (token is String && token.isNotEmpty && token.trim() != _token) {
          _setToken(token);
          log.info('The platform delivered a new push token; registering.');
          if (_credentialsReady) unawaited(register());
        }
      case 'tokenError':
        log.error(
          'The platform could not issue a push token: '
          '${event['message'] ?? 'unknown error'}',
        );
      case 'received':
        final notification = _parse(event['payload']);
        if (notification == null) return;
        bus.received.add(notification);
        // The push may have put a message into the inbox.
        final inbox = _inbox;
        if (inbox != null) unawaited(inbox.refreshUnreadCountQuietly());
        final id = notification.id;
        // iOS background (silent) pushes are delivered, not reported.
        if (id != null &&
            event['background'] != true &&
            _reportedReceived.add(id)) {
          // Android persists `received` while no engine runs; `at` is when
          // the push arrived, so the TTL counts from there.
          final at = event['at'];
          unawaited(
            trackNotificationEvent(
              id,
              PusheeEventType.received,
              at: at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null,
            ),
          );
        }
      case 'opened':
        final notification = _parse(event['payload']);
        if (notification == null) return;
        final actionId = event['actionId'];
        final opened = notification.withActionId(
          actionId is String ? actionId : null,
        );
        bus.opened.add(opened);
        final id = opened.id;
        if (id != null) {
          unawaited(
            trackNotificationEvent(
              id,
              PusheeEventType.clicked,
              action: opened.actionId,
            ),
          );
        }
        _openLaunchUrl(opened);
      case 'liveActivityToken':
        _fromNative(
          'Live Activity token',
          () => enterLiveActivity(
            '${event['activityId']}',
            '${event['activityType']}',
            '${event['token']}',
          ),
        );
      case 'liveActivityEnded':
        _fromNative(
          'Live Activity end',
          () => exitLiveActivity('${event['activityId']}'),
        );
      case 'pushToStartToken':
        _fromNative(
          'push-to-start token',
          () => setPushToStartToken(
            '${event['activityType']}',
            '${event['token']}',
          ),
        );
    }
  }

  /// Opens the launch URL of a tapped notification body (not an action
  /// button) unless the app turned that off. Unsafe URLs are logged and
  /// skipped.
  void _openLaunchUrl(PusheeNotification opened) {
    final raw = opened.launchUrl;
    if (!openLaunchUrl || opened.actionId != null || raw == null) return;
    final url = safeLaunchUrl(raw);
    if (url == null) {
      log.warning('Not opening the launch URL of a push: unsupported URL.');
      return;
    }
    unawaited(
      openUrl(url).then((opened) {
        if (!opened) log.warning('Nothing could open the launch URL.');
      }),
    );
  }

  /// The launch URL when it is safe to hand to the system: absolute, with a
  /// scheme, not `javascript:`, `data:`, `file:` (or similar local / script
  /// schemes). Null otherwise.
  @visibleForTesting
  static Uri? safeLaunchUrl(String? raw) {
    final value = raw?.trim();
    if (value == null || value.isEmpty) return null;
    final Uri url;
    try {
      url = Uri.parse(value);
    } on FormatException {
      return null;
    }
    final scheme = url.scheme.toLowerCase();
    if (scheme.isEmpty || _unsafeSchemes.contains(scheme)) return null;
    if ((scheme == 'http' || scheme == 'https') && url.host.isEmpty) {
      return null;
    }
    return url;
  }

  static const _unsafeSchemes = {
    'javascript',
    'vbscript',
    'data',
    'file',
    'blob',
    'content',
    'about',
  };

  /// Where background action buttons post: an action with a `path` is sent
  /// as `POST [baseUrl]` + path with [headers] by the native layer, without
  /// opening the app. Null forgets it (sign-out); then such buttons open the
  /// app like any other. Only https; kept in the Keychain / Keystore.
  Future<void> setActionEndpoint(
    Uri? baseUrl, {
    Map<String, String> headers = const {},
  }) async {
    if (baseUrl == null) {
      await _platform.secureDelete(StorageKeys.actionEndpoint);
      return;
    }
    if (baseUrl.scheme != 'https' || baseUrl.host.isEmpty) {
      throw ArgumentError.value(baseUrl, 'baseUrl', 'must be an https URL');
    }
    await _platform.secureWrite(
      StorageKeys.actionEndpoint,
      jsonEncode({'base': baseUrl.toString(), 'headers': headers}),
    );
  }

  /// Sets the app icon badge (iOS) and the count the Notification Service
  /// Extension adds `pushee.badge_increment` to. No-op on Android.
  Future<void> setBadgeCount(int count) async {
    try {
      await _platform.setBadgeCount(count < 0 ? 0 : count);
    } catch (e) {
      log.warning('Could not set the badge count: ${e.runtimeType}');
    }
  }

  /// Runs a Live Activity call the native observer asked for; a malformed
  /// event is logged, never thrown into the event stream.
  void _fromNative(String what, Future<void> Function() call) {
    unawaited(
      Future.sync(call).catchError((Object e) {
        log.warning('Ignoring a $what from ActivityKit: ${e.runtimeType}');
      }),
    );
  }

  PusheeNotification? _parse(Object? payload) {
    if (payload is! Map) return null;
    final map = payload.cast<Object?, Object?>();
    // Before consent the native layer is not initialised; an APNs payload
    // is recognised by its `aps` dictionary.
    final ios =
        _info?.platform == 'ios' || (_info == null && map['aps'] is Map);
    return ios
        ? PusheeNotification.fromApns(map)
        : PusheeNotification.fromFcm(map);
  }

  // ---------------------------------------------------------- registration

  /// The `POST /sdk/devices` body (docs/sdk-contract.md, registration).
  @visibleForTesting
  static Map<String, Object?> registrationBody({
    required String deviceSecret,
    required PusheePlatformInfo info,
    required String token,
    required String deviceId,
    required bool notificationsEnabled,
    PusheeApnsEnvironment? apnsEnvironment,
  }) {
    String? blankToNull(String? v) => v == null || v.trim().isEmpty ? null : v;
    final timezone = blankToNull(info.timezone);
    final language = blankToNull(info.language);
    final country = blankToNull(info.country);
    final appVersion = sanitizeVersion(info.appVersion);
    final osVersion = sanitizeVersion(info.osVersion);
    final deviceModel = sanitizeDeviceModel(info.deviceModel);
    return {
      'device_secret': deviceSecret,
      'platform': info.platform,
      'app_identifier': info.appIdentifier,
      'token': token,
      'device_id': deviceId,
      'sdk_version': pusheeSdkVersion,
      if (info.platform == 'ios')
        'apns_environment':
            (apnsEnvironment ??
                    PusheeApnsEnvironment.parse(info.apnsEnvironment) ??
                    PusheeApnsEnvironment.production)
                .wireName,
      'notifications_enabled': notificationsEnabled,
      'timezone': ?timezone,
      'language': ?language,
      'country': ?country,
      'app_version': ?appVersion,
      'os_version': ?osVersion,
      'device_model': ?deviceModel,
    };
  }

  /// Registers (or refreshes) the device. Coalesces concurrent triggers.
  /// Returns true when the device is registered.
  Future<bool> register() {
    if (!_allowed) return Future.value(false);
    final running = _registration;
    if (running != null) {
      _registerAgain = true;
      return running;
    }
    final future = _registerLoop().whenComplete(() => _registration = null);
    _registration = future;
    return future;
  }

  Future<bool> _registerLoop() async {
    var ok = false;
    do {
      _registerAgain = false;
      ok = await _registerOnce();
    } while (_registerAgain);
    if (ok) _kickDrain();
    return ok;
  }

  Future<bool> _registerOnce() async {
    final info = _info;
    final token = _token;
    final secret = _secret;
    final deviceId = _deviceId;
    if (!_credentialsReady ||
        info == null ||
        token == null ||
        secret == null ||
        deviceId == null) {
      return false;
    }
    final blockedUntil = _blockedUntil;
    if (blockedUntil != null && _now().isBefore(blockedUntil)) {
      log.debug(
        'Registration paused until ${blockedUntil.toIso8601String()} '
        '(subscriber_limit_reached).',
      );
      return false;
    }

    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (!_allowed) return false;
      final enabled = await _safeNotificationsEnabled();
      final response = await _api.register(
        registrationBody(
          deviceSecret: secret,
          info: info,
          token: _token ?? token,
          deviceId: deviceId,
          notificationsEnabled: enabled,
          apnsEnvironment: apnsEnvironment,
        ),
      );
      switch (response.outcome) {
        case ApiOutcome.success:
          await _onRegistered(response, enabled);
          return true;
        case ApiOutcome.network:
        case ApiOutcome.server:
        case ApiOutcome.rateLimited:
          final wait = _backoff.forResponse(response, attempt);
          log.debug(
            'Registration failed (${response.describe()}); '
            'retrying in ${wait.inMilliseconds} ms.',
          );
          await _sleep(wait);
          continue;
        case ApiOutcome.unauthenticated:
          return _onRegistration401();
        case ApiOutcome.subscriberLimitReached:
          _blockedUntil = _now().add(const Duration(hours: 1));
          await _platform.secureWrite(
            StorageKeys.registrationBlockedUntil,
            _blockedUntil!.toUtc().toIso8601String(),
          );
          if (!_loggedLimit) {
            _loggedLimit = true;
            log.error(
              'Registration refused: code=subscriber_limit_reached. '
              "The organization's plan admits no more devices. Not "
              'registering this device again for at least an hour. Upgrade '
              'the plan or delete devices in the Pushee dashboard.',
            );
          }
          return false;
        case ApiOutcome.notFound:
          log.error(
            'Registration refused (HTTP 404): no ${info.platform} '
            'app with identifier "${info.appIdentifier}" in this project. '
            'Add the app in the Pushee dashboard.',
          );
          return false;
        case ApiOutcome.invalid:
          log.error(
            'Registration refused (HTTP 422) on '
            '${response.errorFields.join(', ')}: ${response.describe()}',
          );
          return false;
        case ApiOutcome.clientError:
        case ApiOutcome.notModified:
          log.error('Registration refused: ${response.describe()}');
          return false;
      }
    }
    log.warning(
      'Registration did not succeed after $maxAttempts attempts; '
      'trying again on the next foreground or token change.',
    );
    return false;
  }

  /// `notifications_enabled`: the OS permission and the user-level opt-in.
  Future<bool> _safeNotificationsEnabled() async {
    try {
      return await _platform.notificationsEnabled() && _pushEnabled;
    } catch (_) {
      return _lastSentEnabled ?? false;
    }
  }

  Future<void> _onRegistered(ApiResponse response, bool enabled) async {
    final json = response.json ?? const {};
    final id = json['id'];
    if (id is! String || id.isEmpty) {
      log.error('Registration answer has no id; ignoring it.');
      return;
    }
    final previous = _subscriberId;
    _subscriberId = id;
    _lastSentEnabled = enabled;
    _registrationIncomplete = false;
    _loggedLimit = false;
    if (previous != id) {
      await _platform.secureWrite(StorageKeys.subscriberId, id);
    }
    if (_blockedUntil != null) {
      _blockedUntil = null;
      await _platform.secureDelete(StorageKeys.registrationBlockedUntil);
    }
    final identityJson = json['identity'];
    final identity = identityJson is Map
        ? PusheeIdentityState(
            required: identityJson['required'] == true,
            verified: identityJson['verified'] == true,
          )
        : const PusheeIdentityState(required: false, verified: false);
    final created = response.status == 201;
    bus.registered.add(
      PusheeRegistration(
        subscriberId: id,
        identity: identity,
        created: created,
      ),
    );
    log.info(created ? 'Device registered.' : 'Device registration refreshed.');
    await _reidentifyIfNeeded(
      identity,
      newSubscriber: created && previous != id,
    );
  }

  /// docs/sdk-contract.md: identify again when `identity.verified` is false
  /// while a user is signed in (MUST when required, SHOULD when the app uses
  /// hashes). Once per launch, never in a loop.
  Future<void> _reidentifyIfNeeded(
    PusheeIdentityState identity, {
    required bool newSubscriber,
  }) async {
    final externalId = _externalId;
    if (externalId == null) return;
    final usesHashes = identityHashProvider != null || _identityHash != null;
    final needed =
        newSubscriber ||
        (!identity.verified && (identity.required || usesHashes));
    if (!needed || _identifiedThisLaunch) return;
    if (_outbox.any((op) => op.kind == OutboxKind.identity)) return;
    _identifiedThisLaunch = true;
    var hash = _identityHash;
    if (!identity.verified && identityHashProvider != null) {
      hash = await _fetchHash(externalId) ?? hash;
    }
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.identity,
        payload: {'external_id': externalId, 'identity_hash': hash},
        createdAt: _now(),
      ),
    );
  }

  Future<String?> _fetchHash(String externalId) async {
    try {
      final fresh = validateIdentityHash(
        await identityHashProvider!(externalId),
      );
      if (fresh != null && fresh != _identityHash) {
        _identityHash = fresh;
        log.sensitive(fresh);
        await _platform.secureWrite(StorageKeys.identityHash, fresh);
      }
      return fresh;
    } catch (e) {
      log.warning('The identity hash provider failed: ${e.runtimeType}');
      return null;
    }
  }

  /// docs/sdk-contract.md, "Recovering from 401" on registration: a new
  /// secret does not help; only a new token does. Android can get one; iOS
  /// cannot.
  Future<bool> _onRegistration401() async {
    if (_info?.platform == 'android' && !_rotatedTokenThisLaunch) {
      _rotatedTokenThisLaunch = true;
      log.warning(
        'This push token is registered with another device secret '
        '(HTTP 401). Requesting a new FCM token and registering it.',
      );
      try {
        final fresh = await _platform.rotateToken();
        if (fresh != null && fresh.isNotEmpty && fresh != _token) {
          _setToken(fresh);
          return await _registerOnce();
        }
      } catch (e) {
        log.error('Could not rotate the FCM token: ${e.runtimeType}');
      }
    }
    log.error(
      _info?.platform == 'ios'
          ? 'Registration refused (HTTP 401): this APNs token is bound to a '
                'device secret this installation no longer has (lost Keychain '
                'item). iOS cannot be forced to issue a new token, so this device '
                'stays unregistered until the OS rotates the token, or an '
                'operator deletes the subscriber in the dashboard. The secret is '
                'not regenerated.'
          : 'Registration refused (HTTP 401): the push token is bound to another '
                'device secret, or the app key is wrong. Giving up until the next '
                'launch.',
    );
    return false;
  }

  // ------------------------------------------------------------ public ops

  Future<void> onForeground() async {
    if (!_started || !_credentialsReady || !_allowed) return;
    if (_token == null) {
      try {
        final token = await _platform.getToken();
        if (token != null && token.isNotEmpty) _setToken(token);
      } catch (_) {}
    }
    final enabled = await _safeNotificationsEnabled();
    if (_registrationIncomplete || enabled != _lastSentEnabled) {
      await register();
    }
    _kickDrain();
    final inbox = _inbox;
    if (inbox != null) unawaited(inbox.refreshUnreadCountQuietly());
  }

  Future<bool> requestPermission() async {
    final enabled = await _platform.requestPermission();
    if (_started &&
        _credentialsReady &&
        (enabled && _pushEnabled) != _lastSentEnabled) {
      await register();
    }
    return enabled;
  }

  /// The OS permission state (rule 13), without prompting.
  Future<bool> hasPermission() => _platform.notificationsEnabled();

  /// Stores the consent decision. Giving it starts registration (and
  /// replays calls made meanwhile); revoking it stops all further requests.
  /// The device secret and queued requests are kept, so consent given again
  /// resumes with the same device (a new secret for a known token would be
  /// locked out, docs/sdk-contract.md rule 3).
  Future<void> setConsentGiven(bool given) async {
    await _platform.secureWrite(StorageKeys.consentGiven, '$given');
    final was = _consented;
    _consented = given;
    if (!consentRequired || !_started || given == was) return;
    if (!given) {
      log.info('Consent revoked; Pushee sends nothing from now on.');
      return;
    }
    log.info('Consent given; registering.');
    if (!_booted) return _boot();
    await _replayDeferred();
    if (_credentialsReady) {
      await register();
      _kickDrain();
    }
  }

  /// The user-level opt-out. Registration sends `notifications_enabled =
  /// permission && pushEnabled`; a change registers again at once.
  Future<void> setPushEnabled(bool enabled) async {
    await _platform.secureWrite(StorageKeys.pushEnabled, '$enabled');
    if (enabled == _pushEnabled) return;
    _pushEnabled = enabled;
    if (_started && _credentialsReady) await register();
  }

  /// Answers the native layer: show this foreground notification? Shows
  /// when no handler is set, the handler throws or it does not answer
  /// within [presentationTimeout].
  Future<bool> shouldPresent(Map<Object?, Object?> payload) async {
    final handler = presentationHandler;
    final notification = _parse(payload);
    if (handler == null || notification == null) return true;
    try {
      return await Future.sync(
        () => handler(notification),
      ).timeout(presentationTimeout);
    } catch (e) {
      log.warning(
        'The foreground presentation handler failed or timed out '
        '(${e.runtimeType}); showing the notification.',
      );
      return true;
    }
  }

  /// Keeps [op] for later when consent is missing. Returns true if deferred.
  bool _deferUntilConsent(Future<void> Function() op) {
    if (_allowed) return false;
    _deferred.add(op);
    if (_deferred.length > maxOutbox) _deferred.removeAt(0);
    log.debug('No consent yet; keeping the call until consent is given.');
    return true;
  }

  Future<void> _replayDeferred() async {
    while (_deferred.isNotEmpty && _allowed) {
      await _deferred.removeAt(0)();
    }
  }

  Future<void> login(String externalId, {String? identityHash}) async {
    final id = validateExternalId(externalId);
    final hash = validateIdentityHash(identityHash);
    if (_deferUntilConsent(() => login(id, identityHash: hash))) return;
    _externalId = id;
    _identityHash = hash;
    log.sensitive(hash);
    await _platform.secureWrite(StorageKeys.externalId, id);
    if (hash != null) {
      await _platform.secureWrite(StorageKeys.identityHash, hash);
    } else {
      await _platform.secureDelete(StorageKeys.identityHash);
    }
    _identifiedThisLaunch = true;
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.identity,
        payload: {'external_id': id, 'identity_hash': hash},
        createdAt: _now(),
      ),
    );
    _inboxOwnerChangedAfterDrain();
  }

  Future<void> logout({Iterable<String> removeTags = const []}) async {
    final removals = {for (final key in removeTags) key: null};
    if (removals.isNotEmpty) validateTags(removals);
    if (_deferUntilConsent(() => logout(removeTags: removals.keys))) return;
    _externalId = null;
    _identityHash = null;
    await _platform.secureDelete(StorageKeys.externalId);
    await _platform.secureDelete(StorageKeys.identityHash);
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.identity,
        payload: {'external_id': null},
        createdAt: _now(),
      ),
    );
    _inboxOwnerChangedAfterDrain();
    if (removals.isNotEmpty) await setTags(removals);
  }

  Future<void> setTags(Map<String, Object?> tags) async {
    final validated = validateTags(tags);
    if (_deferUntilConsent(() => setTags(validated))) return;
    // Merge into a queued tags update when the result stays within the
    // per-request limit; the server merges the same way.
    final last = _outbox.lastOrNull;
    if (last != null && last.kind == OutboxKind.tags && !_isInFlight(last)) {
      final merged = {
        ...(last.payload['tags'] as Map).cast<String, Object?>(),
        ...validated,
      };
      if (merged.length <= PusheeLimits.maxTagsPerDevice) {
        last.payload = {'tags': merged};
        await _saveOutbox();
        _kickDrain();
        return;
      }
    }
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.tags,
        payload: {'tags': validated},
        createdAt: _now(),
      ),
    );
  }

  // ------------------------------------------------------- live activities

  /// From the native layer once it was initialised, else from the Flutter
  /// target platform (before consent).
  bool get _isIos {
    final platform = _info?.platform;
    if (platform != null) return platform == 'ios';
    return defaultTargetPlatform == TargetPlatform.iOS;
  }

  void _requireIos() {
    if (!_isIos) {
      throw const PusheeUnsupportedPlatformException(
        'Live Activities are only available on iOS',
      );
    }
  }

  /// Registers (or replaces) the update token of a running Live Activity.
  Future<void> enterLiveActivity(
    String activityId,
    String activityType,
    String token,
  ) async {
    final id = validateLiveActivityId(activityId);
    final type = validateLiveActivityType(activityType);
    final hex = normalizeLiveActivityToken(token);
    _requireIos();
    log.sensitive(hex);
    if (_deferUntilConsent(() => enterLiveActivity(id, type, hex))) return;
    await _enqueueLiveActivity(
      OutboxOp(
        kind: OutboxKind.liveActivity,
        payload: {'activity_id': id, 'activity_type': type, 'token': hex},
        createdAt: _now(),
      ),
    );
  }

  /// Removes this device's token for a Live Activity (it ended).
  Future<void> exitLiveActivity(String activityId) async {
    final id = validateLiveActivityId(activityId);
    _requireIos();
    if (_deferUntilConsent(() => exitLiveActivity(id))) return;
    await _enqueueLiveActivity(
      OutboxOp(
        kind: OutboxKind.liveActivity,
        payload: {'activity_id': id, 'token': null},
        createdAt: _now(),
      ),
    );
  }

  /// Registers the push-to-start token of an activity type (iOS 17.2+).
  Future<void> setPushToStartToken(String activityType, String token) async {
    final type = validateLiveActivityType(activityType);
    final hex = normalizeLiveActivityToken(token);
    _requireIos();
    log.sensitive(hex);
    if (_deferUntilConsent(() => setPushToStartToken(type, hex))) return;
    await _enqueueLiveActivity(
      OutboxOp(
        kind: OutboxKind.pushToStart,
        payload: {'activity_type': type, 'token': hex},
        createdAt: _now(),
      ),
    );
  }

  /// Removes the push-to-start token of an activity type.
  Future<void> removePushToStartToken(String activityType) async {
    final type = validateLiveActivityType(activityType);
    _requireIos();
    if (_deferUntilConsent(() => removePushToStartToken(type))) return;
    await _enqueueLiveActivity(
      OutboxOp(
        kind: OutboxKind.pushToStart,
        payload: {'activity_type': type, 'token': null},
        createdAt: _now(),
      ),
    );
  }

  /// iOS 16.1+: lets the native layer observe ActivityKit for the default
  /// `PusheeLiveActivityAttributes` type and report its tokens.
  Future<void> setupDefaultLiveActivities() async {
    _requireIos();
    await _platform.setupDefaultLiveActivities();
  }

  /// Only the latest change per activity id / activity type matters.
  Future<void> _enqueueLiveActivity(OutboxOp op) {
    final key = op.kind == OutboxKind.liveActivity
        ? 'activity_id'
        : 'activity_type';
    _outbox.removeWhere(
      (o) =>
          o.kind == op.kind &&
          o.payload[key] == op.payload[key] &&
          !_isInFlight(o),
    );
    return _enqueue(op);
  }

  Future<void> trackNotificationEvent(
    String notificationId,
    PusheeEventType type, {
    String? action,
    DateTime? at,
  }) async {
    if (!_allowed) {
      // Events are dropped, not kept: they only matter close to the push.
      log.debug('No consent; dropping a ${type.wireName} event.');
      return;
    }
    if (notificationId.isEmpty ||
        notificationId.length > PusheeLimits.notificationIdMaxLength) {
      log.warning('Ignoring an event with an invalid notification id.');
      return;
    }
    if (type != PusheeEventType.received) {
      await _rememberOpened(notificationId);
    }
    final safeAction =
        action != null &&
            action.isNotEmpty &&
            action.length <= PusheeLimits.eventActionMaxLength
        ? action
        : null;
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.event,
        payload: {
          'notification': notificationId,
          'type': type.wireName,
          'action': ?safeAction,
        },
        createdAt: at ?? _now(),
      ),
    );
  }

  /// Queues a custom app event (`POST /sdk/devices/{id}/events`). Throws
  /// [ArgumentError] for an event the server would refuse; such an event is
  /// never queued. Events are sent in batches of up to 50 once the device is
  /// registered, survive an app kill and are dropped after
  /// [customEventTtl]. Without consent they are dropped.
  Future<void> trackEvent(
    String name, {
    Map<String, Object?>? properties,
    num? value,
  }) async {
    final event = validateCustomEvent(
      name,
      properties: properties,
      value: value,
    );
    if (!_allowed) {
      log.debug('No consent; dropping the custom event "$name".');
      return;
    }
    final openedId = _lastOpenedId;
    final openedAt = _lastOpenedAt;
    if (openedId != null &&
        openedAt != null &&
        _now().difference(openedAt) <= attributionWindow) {
      event['notification'] = openedId;
    }
    // Append to the queued batch when it is the last request, not being
    // sent and not full; otherwise start a new batch.
    final last = _outbox.lastOrNull;
    if (last != null &&
        last.kind == OutboxKind.customEvents &&
        !_isInFlight(last) &&
        (last.payload['events'] as List).length <
            PusheeLimits.customEventsPerRequest) {
      last.payload = {
        'events': [...(last.payload['events'] as List), event],
      };
      _trimCustomEvents();
      await _saveOutbox();
      _kickDrain();
      return;
    }
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.customEvents,
        payload: {
          'events': [event],
        },
        createdAt: _now(),
      ),
    );
  }

  // ------------------------------------------------------------- in-app

  /// Whether in-app messages may be fetched and reported (started, consent,
  /// credentials in place).
  bool get inAppAllowed => _started && _credentialsReady && _allowed;

  /// `GET .../in-app-messages`. Null when the device is not registered yet
  /// or may not send. A 401 registers again once and retries once
  /// (docs/in-app-messages.md, client algorithm step 2); every other
  /// outcome is returned for the caller to fall back to its cache.
  Future<ApiResponse?> fetchInAppMessages({
    String? etag,
    String? language,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final subscriberId = _subscriberId;
      final secret = _secret;
      if (!inAppAllowed || subscriberId == null || secret == null) return null;
      final response = await _api.inAppMessages(
        subscriberId: subscriberId,
        deviceSecret: secret,
        language: language,
        etag: etag,
      );
      if (response.outcome != ApiOutcome.unauthenticated || attempt > 0) {
        return response;
      }
      log.info(
        'In-app message fetch got HTTP 401; registering again and '
        'retrying once.',
      );
      if (!await register()) return response;
    }
    return null;
  }

  /// Queues an in-app message event (`impression`, `click` with
  /// [buttonId], `dismiss`) in the outbox. Dropped without consent.
  Future<void> trackInAppEvent(
    String messageId,
    String type, {
    String? buttonId,
  }) async {
    if (!_allowed) {
      log.debug('No consent; dropping an in-app $type event.');
      return;
    }
    if (messageId.isEmpty ||
        messageId.length > PusheeLimits.notificationIdMaxLength) {
      log.warning('Ignoring an in-app event with an invalid message id.');
      return;
    }
    final safeButton =
        type == 'click' &&
            buttonId != null &&
            buttonId.isNotEmpty &&
            buttonId.length <= 32
        ? buttonId
        : null;
    await _enqueue(
      OutboxOp(
        kind: OutboxKind.inAppEvent,
        payload: {'message': messageId, 'type': type, 'button_id': ?safeButton},
        createdAt: _now(),
      ),
    );
  }

  Future<void> _rememberOpened(String notificationId) async {
    _lastOpenedId = notificationId;
    _lastOpenedAt = _now();
    if (!_credentialsReady) return;
    await _platform.secureWrite(
      StorageKeys.lastOpenedNotification,
      jsonEncode({
        'id': notificationId,
        'at': _lastOpenedAt!.toUtc().toIso8601String(),
      }),
    );
  }

  Future<void> _loadLastOpened() async {
    if (_lastOpenedId != null) {
      // An open reported before boot finished is newer; store it.
      await _rememberOpened(_lastOpenedId!);
      return;
    }
    final raw = await _platform.secureRead(StorageKeys.lastOpenedNotification);
    if (raw == null) return;
    try {
      final json = jsonDecode(raw);
      if (json is Map && json['id'] is String) {
        final at = DateTime.tryParse('${json['at']}');
        if (at != null) {
          _lastOpenedId = json['id'] as String;
          _lastOpenedAt = at;
        }
      }
    } on FormatException {
      // Ignore a corrupt value.
    }
  }

  /// Drops the oldest queued custom events beyond [maxCustomEvents].
  void _trimCustomEvents() {
    var excess =
        _outbox
            .where((o) => o.kind == OutboxKind.customEvents)
            .fold<int>(0, (n, o) => n + (o.payload['events'] as List).length) -
        maxCustomEvents;
    if (excess <= 0) return;
    log.debug('The custom event queue is full; dropping the $excess oldest.');
    for (final op in [..._outbox]) {
      if (excess <= 0) break;
      if (op.kind != OutboxKind.customEvents || _isInFlight(op)) continue;
      final events = op.payload['events'] as List;
      if (events.length <= excess) {
        _outbox.remove(op);
        excess -= events.length;
      } else {
        op.payload = {'events': events.sublist(excess)};
        excess = 0;
      }
    }
  }

  /// Secure storage for the in-app message cache and state. Nothing is
  /// stored before consent.
  Future<String?> readLocal(String key) async {
    try {
      return await _platform.secureRead(key);
    } catch (_) {
      return null;
    }
  }

  Future<void> writeLocal(String key, String value) async {
    if (!_allowed) return;
    try {
      await _platform.secureWrite(key, value);
    } catch (_) {}
  }

  /// Opens [url] outside the app (browser, or the app that handles it).
  Future<bool> openUrl(Uri url) async {
    try {
      return await _platform.openUrl(url);
    } catch (e) {
      log.warning('Could not open a URL: ${e.runtimeType}');
      return false;
    }
  }

  // ----------------------------------------------------------------- inbox

  /// Inbox calls are retried at most this often inside one call (they are
  /// interactive and never queued).
  static const inboxMaxAttempts = 3;

  /// A `Retry-After` longer than this is not waited for in an inbox call.
  static const inboxMaxRetryAfter = Duration(seconds: 10);

  /// The Message Center, created on first use. From then on its unread
  /// count is refreshed on resume and when a push arrives.
  PusheeInboxController get inbox {
    final existing = _inbox;
    if (existing != null) return existing;
    final created = PusheeInboxController(_ClientInboxSource(this));
    _inbox = created;
    unawaited(created.refreshUnreadCountQuietly());
    return created;
  }

  /// After login / logout: once the identity call went out, the inbox may
  /// belong to another owner.
  void _inboxOwnerChangedAfterDrain() {
    final inbox = _inbox;
    if (inbox == null) return;
    final drain = _drain;
    unawaited(
      (drain ?? Future<void>.value()).then((_) => inbox.ownerChanged()),
    );
  }

  /// Runs one inbox request: network / 5xx / 429 retried with backoff (at
  /// most [inboxMaxAttempts] attempts), a 401 registers again once and
  /// retries. Anything else throws [PusheeInboxException].
  Future<ApiResponse> _inboxCall(
    Future<ApiResponse> Function(String subscriberId, String secret) call, {
    bool notFoundIsSuccess = false,
  }) async {
    var attempt = 0;
    var reregistered = false;
    while (true) {
      final subscriberId = _subscriberId;
      final secret = _secret;
      if (!_allowed || subscriberId == null || secret == null) {
        throw const PusheeInboxException(PusheeInboxErrorKind.notRegistered);
      }
      final response = await call(subscriberId, secret);
      if (response.outcome == ApiOutcome.success ||
          (notFoundIsSuccess && response.outcome == ApiOutcome.notFound)) {
        return response;
      }
      final retryAfter = response.retryAfter;
      if (response.isRetryable &&
          attempt < inboxMaxAttempts - 1 &&
          (retryAfter == null || retryAfter <= inboxMaxRetryAfter)) {
        final wait = _backoff.forResponse(response, attempt);
        log.debug(
          'Inbox request failed (${response.describe()}); '
          'retrying in ${wait.inMilliseconds} ms.',
        );
        attempt++;
        await _sleep(wait);
        continue;
      }
      if (response.outcome == ApiOutcome.unauthenticated && !reregistered) {
        reregistered = true;
        log.info(
          'Inbox request got HTTP 401; registering again and '
          'retrying once.',
        );
        if (await register()) continue;
      }
      if (response.outcome == ApiOutcome.unauthenticated) {
        log.error('Inbox request refused (HTTP 401) after registering again.');
      }
      throw _inboxError(response);
    }
  }

  static PusheeInboxException _inboxError(ApiResponse response) {
    final kind = switch (response.outcome) {
      ApiOutcome.network => PusheeInboxErrorKind.network,
      ApiOutcome.server => PusheeInboxErrorKind.server,
      ApiOutcome.rateLimited => PusheeInboxErrorKind.rateLimited,
      ApiOutcome.unauthenticated => PusheeInboxErrorKind.unauthenticated,
      ApiOutcome.notFound => PusheeInboxErrorKind.notFound,
      ApiOutcome.invalid => PusheeInboxErrorKind.invalid,
      ApiOutcome.subscriberLimitReached ||
      ApiOutcome.clientError ||
      ApiOutcome.notModified ||
      ApiOutcome.success => PusheeInboxErrorKind.clientError,
    };
    final message = response.json?['message'];
    return PusheeInboxException(
      kind,
      status: response.status,
      message: message is String ? message : null,
    );
  }

  // ---------------------------------------------------------------- outbox

  OutboxOp? _inFlight;
  bool _isInFlight(OutboxOp op) => identical(op, _inFlight);

  Future<void> _enqueue(OutboxOp op) async {
    if (op.kind == OutboxKind.identity) {
      // Only the latest identity matters.
      _outbox.removeWhere(
        (o) => o.kind == OutboxKind.identity && !_isInFlight(o),
      );
    }
    _outbox.add(op);
    if (op.kind == OutboxKind.customEvents) _trimCustomEvents();
    while (_outbox.length > maxOutbox) {
      final dropIndex = _outbox.indexWhere(
        (o) =>
            (o.kind.isEvent || o.kind == OutboxKind.customEvents) &&
            !_isInFlight(o),
      );
      _outbox.removeAt(dropIndex >= 0 ? dropIndex : 0);
    }
    await _saveOutbox();
    _kickDrain();
  }

  Future<void> _saveOutbox() async {
    if (!_credentialsReady) return;
    if (_outbox.isEmpty) {
      await _platform.secureDelete(StorageKeys.outbox);
    } else {
      await _platform.secureWrite(
        StorageKeys.outbox,
        OutboxOp.encodeAll(_outbox),
      );
    }
  }

  bool _expired(OutboxOp op) {
    final ttl = switch (op.kind) {
      OutboxKind.event || OutboxKind.inAppEvent => eventTtl,
      OutboxKind.customEvents => customEventTtl,
      _ => opTtl,
    };
    return _now().difference(op.createdAt) > ttl;
  }

  void _kickDrain() {
    if (!_started || !_credentialsReady || !_allowed) return;
    if (_drain != null) {
      _drainAgain = true;
      return;
    }
    _drain = _drainLoop().whenComplete(() {
      _drain = null;
      if (_drainAgain) {
        _drainAgain = false;
        _kickDrain();
      }
    });
  }

  Future<void> _drainLoop() async {
    for (final op in _outbox) {
      op.attempts = 0;
      op.reregistered = false;
    }
    while (_outbox.isNotEmpty && _allowed) {
      final subscriberId = _subscriberId;
      final secret = _secret;
      if (subscriberId == null || secret == null) return;
      final op = _outbox.first;
      if (_expired(op)) {
        _outbox.removeAt(0);
        log.debug('Dropped an expired ${op.kind.name} request.');
        await _saveOutbox();
        continue;
      }
      _inFlight = op;
      final ApiResponse response;
      try {
        response = await _send(op, subscriberId, secret);
      } finally {
        _inFlight = null;
      }
      if (response.outcome == ApiOutcome.success) {
        if (op.kind == OutboxKind.tags) _warnRejectedTags(response);
        _outbox.remove(op);
        await _saveOutbox();
        continue;
      }
      if (response.isRetryable) {
        if (op.attempts >= maxAttempts - 1) {
          log.warning(
            '${op.kind.name} request failed ${op.attempts + 1} times '
            '(${response.describe()}); keeping it for later.',
          );
          return;
        }
        final wait = _backoff.forResponse(response, op.attempts);
        op.attempts++;
        await _sleep(wait);
        continue;
      }
      if (response.outcome == ApiOutcome.unauthenticated && !op.reregistered) {
        // Deactivated device or secret mismatch: register again (that
        // reactivates the device), then retry once.
        op.reregistered = true;
        log.info(
          '${op.kind.name} request got HTTP 401; registering again '
          'and retrying once.',
        );
        if (await register()) continue;
      }
      if (response.outcome == ApiOutcome.invalid &&
          op.kind == OutboxKind.identity &&
          response.errorFields.contains('identity_hash') &&
          identityHashProvider != null &&
          !op.hashRefreshed &&
          op.payload['external_id'] is String) {
        op.hashRefreshed = true;
        final previous = op.payload['identity_hash'];
        final fresh = await _fetchHash(op.payload['external_id'] as String);
        if (fresh != null && fresh != previous) {
          log.info(
            'Identity hash refused (HTTP 422); retrying once with a '
            'fresh hash from the identity hash provider.',
          );
          op.payload = {...op.payload, 'identity_hash': fresh};
          continue;
        }
      }
      _outbox.remove(op);
      await _saveOutbox();
      log.error(
        '${op.kind.name} request refused (${response.describe()}'
        '${response.errorFields.isEmpty ? '' : ' on ${response.errorFields.join(', ')}'}); '
        'dropped.',
      );
    }
  }

  /// A tag value that does not fit the type the project declared for its
  /// key is left out, not refused: the server lists the keys in
  /// `rejected_tags`. Only the keys are logged, never the values.
  void _warnRejectedTags(ApiResponse response) {
    final rejected = response.json?['rejected_tags'];
    if (rejected is! List) return;
    final keys = rejected.whereType<String>().toList();
    if (keys.isEmpty) return;
    log.warning(
      'Tags left out because the value does not fit the type the project '
      'declared: ${keys.join(', ')}.',
    );
  }

  Future<ApiResponse> _send(OutboxOp op, String subscriberId, String secret) {
    switch (op.kind) {
      case OutboxKind.identity:
        return _api.identify(
          subscriberId: subscriberId,
          deviceSecret: secret,
          externalId: op.payload['external_id'] as String?,
          identityHash: op.payload['identity_hash'] as String?,
        );
      case OutboxKind.tags:
        return _api.tags(
          subscriberId: subscriberId,
          deviceSecret: secret,
          tags: (op.payload['tags'] as Map).cast<String, Object?>(),
        );
      case OutboxKind.liveActivity:
        final activityId = op.payload['activity_id'] as String;
        final token = op.payload['token'] as String?;
        return token == null
            ? _api.exitLiveActivity(
                subscriberId: subscriberId,
                deviceSecret: secret,
                activityId: activityId,
              )
            : _api.enterLiveActivity(
                subscriberId: subscriberId,
                deviceSecret: secret,
                activityId: activityId,
                activityType: op.payload['activity_type'] as String,
                token: token,
              );
      case OutboxKind.pushToStart:
        final activityType = op.payload['activity_type'] as String;
        final token = op.payload['token'] as String?;
        return token == null
            ? _api.removePushToStartToken(
                subscriberId: subscriberId,
                deviceSecret: secret,
                activityType: activityType,
              )
            : _api.setPushToStartToken(
                subscriberId: subscriberId,
                deviceSecret: secret,
                activityType: activityType,
                token: token,
              );
      case OutboxKind.event:
        return _api.event(
          subscriberId: subscriberId,
          deviceSecret: secret,
          notificationId: op.payload['notification'] as String,
          type: op.payload['type'] as String,
          action: op.payload['action'] as String?,
        );
      case OutboxKind.customEvents:
        return _api.customEvents(
          subscriberId: subscriberId,
          deviceSecret: secret,
          events: [
            for (final e in op.payload['events'] as List)
              (e as Map).cast<String, Object?>(),
          ],
        );
      case OutboxKind.inAppEvent:
        return _api.inAppEvent(
          subscriberId: subscriberId,
          deviceSecret: secret,
          messageId: op.payload['message'] as String,
          type: op.payload['type'] as String,
          buttonId: op.payload['button_id'] as String?,
        );
    }
  }

  /// Completes when no registration or queued request is in progress.
  @visibleForTesting
  Future<void> idle() async {
    for (var i = 0; i < 1000; i++) {
      await Future<void>.delayed(Duration.zero);
      final registration = _registration;
      final drain = _drain;
      if (registration == null && drain == null) {
        await Future<void>.delayed(Duration.zero);
        if (_registration == null && _drain == null) return;
        continue;
      }
      await registration;
      await drain;
    }
  }

  @visibleForTesting
  List<OutboxOp> get outbox => List.unmodifiable(_outbox);

  Future<void> dispose() async {
    _platform.setPresentationHandler(null);
    await _nativeEvents?.cancel();
    _nativeEvents = null;
    _inbox?.dispose();
    _inbox = null;
    if (_ownsHttpClient) _http.close();
  }
}

/// [PusheeInboxSource] over the client's device credentials.
class _ClientInboxSource implements PusheeInboxSource {
  _ClientInboxSource(this._client);

  final PusheeClient _client;

  PusheeApi get _api => _client._api;

  static const _invalid = PusheeInboxException(
    PusheeInboxErrorKind.invalidResponse,
  );

  @override
  Future<PusheeInboxPage> list({
    int? limit,
    String? cursor,
    bool unreadOnly = false,
  }) async {
    final response = await _client._inboxCall(
      (s, secret) => _api.inboxList(
        subscriberId: s,
        deviceSecret: secret,
        limit: limit,
        cursor: cursor,
        unreadOnly: unreadOnly,
      ),
    );
    return PusheeInboxPage.tryParse(response.json) ?? (throw _invalid);
  }

  @override
  Future<int> unreadCount() async {
    final response = await _client._inboxCall(
      (s, secret) =>
          _api.inboxUnreadCount(subscriberId: s, deviceSecret: secret),
    );
    final count = response.json?['unread_count'];
    if (count is! int) throw _invalid;
    return count < 0 ? 0 : count;
  }

  @override
  Future<PusheeInboxMessage> markRead(String messageId) =>
      _setRead(messageId, true);

  @override
  Future<PusheeInboxMessage> markUnread(String messageId) =>
      _setRead(messageId, false);

  Future<PusheeInboxMessage> _setRead(String messageId, bool read) async {
    final response = await _client._inboxCall(
      (s, secret) => _api.inboxSetRead(
        subscriberId: s,
        deviceSecret: secret,
        messageId: messageId,
        read: read,
      ),
    );
    return PusheeInboxMessage.tryParse(response.json) ?? (throw _invalid);
  }

  @override
  Future<int> markAllRead() async {
    final response = await _client._inboxCall(
      (s, secret) =>
          _api.inboxMarkAllRead(subscriberId: s, deviceSecret: secret),
    );
    final count = response.json?['unread_count'];
    return count is int && count > 0 ? count : 0;
  }

  @override
  Future<void> delete(String messageId) async {
    await _client._inboxCall(
      (s, secret) => _api.inboxDelete(
        subscriberId: s,
        deviceSecret: secret,
        messageId: messageId,
      ),
      notFoundIsSuccess: true,
    );
  }
}
