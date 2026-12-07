import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter/foundation.dart';

import '../api.dart';
import '../logger.dart';
import 'evaluator.dart';
import 'models.dart';

/// Storage keys (secure storage, local only).
abstract final class InAppStorageKeys {
  static const cache = 'iam_cache';
  static const state = 'iam_state';
}

/// A button tap, passed to the click listener before the SDK performs the
/// action.
class PusheeInAppClick {
  const PusheeInAppClick({
    required this.messageId,
    required this.buttonId,
    required this.action,
  });

  final String messageId;
  final String buttonId;
  final PusheeInAppAction action;
}

typedef PusheeInAppClickListener = void Function(PusheeInAppClick click);

/// Handles a `deep_link` button URL inside the app. Return true when
/// handled; false lets the SDK hand the URL to the OS (which routes the
/// app's own schemes and universal / app links back to the app).
typedef PusheeDeepLinkHandler = FutureOr<bool> Function(Uri url);

typedef InAppTimerFactory =
    Timer Function(Duration delay, void Function() callback);

/// What the controller needs from the SDK core. [PusheeClient] provides it
/// in the app; tests fake it.
abstract interface class InAppBackend {
  PusheeLogger get log;

  /// False before consent or before the SDK started: nothing is fetched,
  /// shown or reported.
  bool get allowed;

  /// Null until the device is registered.
  String? get subscriberId;

  /// `GET .../in-app-messages`; null when it could not be sent.
  Future<ApiResponse?> fetch({String? etag});

  /// Queues an `impression`, `click` or `dismiss` event.
  Future<void> report(String messageId, String type, {String? buttonId});

  Future<String?> read(String key);
  Future<void> write(String key, String value);

  Future<bool> openUrl(Uri url);
  Future<void> requestPushPermission();
  Future<void> setTag(String key, Object value);
}

/// The client algorithm of docs/in-app-messages.md: sessions, fetch with
/// cache, evaluation, one message at a time, events.
class InAppController {
  InAppController({
    DateTime Function()? clock,
    InAppTimerFactory? timer,
    this.fetchInterval = const Duration(minutes: 1),
    this.sessionTimeout = const Duration(minutes: 30),
    this.maxStateEntries = 500,
  }) : _now = clock ?? DateTime.now,
       _timer = timer ?? Timer.new;

  final DateTime Function() _now;
  final InAppTimerFactory _timer;

  /// At most one fetch per this interval.
  final Duration fetchInterval;

  /// A session starts again after at least this long in the background.
  final Duration sessionTimeout;
  final int maxStateEntries;

  /// The message on screen. [PusheeInAppMessageHost] renders it.
  final ValueNotifier<PusheeInAppMessage?> current = ValueNotifier(null);

  PusheeInAppClickListener? clickListener;
  PusheeDeepLinkHandler? deepLinkHandler;

  InAppBackend? _backend;
  Future<void> _loaded = Future.value();

  final Map<String, Object> _triggers = {};
  bool _paused = false;
  bool _foreground = false;
  bool _sessionActive = false;
  DateTime? _sessionStartedAt;
  DateTime? _backgroundSince;
  final Set<String> _shownThisSession = {};
  bool _fetchedThisSession = false;

  List<PusheeInAppMessage> _messages = const [];
  Object? _rawMessages;
  String? _etag;
  String? _cacheSubscriberId;
  Map<String, InAppShownState> _state = {};
  DateTime? _lastFetch;
  DateTime? _retryUntil;

  final List<Timer> _sessionTimers = [];
  Timer? _dismissTimer;

  bool get isPaused => _paused;
  Map<String, Object> get triggers => Map.unmodifiable(_triggers);

  @visibleForTesting
  List<PusheeInAppMessage> get messages => _messages;

  @visibleForTesting
  Map<String, InAppShownState> get localState => Map.unmodifiable(_state);

  /// Connects the SDK core and loads the cache and state from storage.
  Future<void> attach(InAppBackend backend) {
    _backend = backend;
    return _loaded = _load(backend);
  }

  void detach() {
    _backend = null;
    _cancelSessionTimers();
    _dismissTimer?.cancel();
    _dismissTimer = null;
    current.value = null;
  }

  // ------------------------------------------------------------ public API

  void addTrigger(String key, Object value) {
    _triggers[key] = value;
    unawaited(evaluate(const NoMoment()));
  }

  void removeTrigger(String key) {
    if (_triggers.remove(key) != null) unawaited(evaluate(const NoMoment()));
  }

  void clearTriggers() {
    if (_triggers.isEmpty) return;
    _triggers.clear();
    unawaited(evaluate(const NoMoment()));
  }

  Future<void> triggerEvent(String name) => evaluate(EventMoment(name));

  void pause() => _paused = true;

  void resume() {
    if (!_paused) return;
    _paused = false;
    unawaited(evaluate(const NoMoment()));
  }

  // ------------------------------------------------------------- lifecycle

  /// Session rule: the first foreground of the process, or a foreground
  /// after at least [sessionTimeout] in the background (`hidden` /
  /// `paused`). `inactive` (system dialogs, app switcher) is not background.
  void lifecycleChanged(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        final since = _backgroundSince;
        _backgroundSince = null;
        _foreground = true;
        // Before attach (Pushee.init still running) nothing starts; init
        // starts the session when the app is in the foreground.
        if (_backend == null) return;
        if (!_sessionActive ||
            (since != null && _now().difference(since) >= sessionTimeout)) {
          unawaited(startSession());
        } else if (since != null) {
          unawaited(evaluate(const NoMoment()));
        }
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _backgroundSince ??= _now();
        _foreground = false;
      case AppLifecycleState.inactive:
        break;
    }
  }

  @visibleForTesting
  Future<void> startSession() async {
    _foreground = true;
    _sessionActive = true;
    _sessionStartedAt = _now();
    _shownThisSession.clear();
    _fetchedThisSession = false;
    _cancelSessionTimers();
    await _loaded;
    await _refresh();
    _evaluateNow(const SessionStartMoment());
    _scheduleSessionTimers();
  }

  /// The device registered (first launch, or later than the session
  /// start): fetch now if this session has no fresh list yet.
  Future<void> onRegistered() async {
    if (!_sessionActive || _fetchedThisSession) return;
    await _loaded;
    await _refresh();
    _evaluateNow(const NoMoment());
    _scheduleSessionTimers();
  }

  // ----------------------------------------------------------------- fetch

  Future<void> _refresh() async {
    final backend = _backend;
    if (backend == null || !backend.allowed) return;
    final subscriberId = backend.subscriberId;
    if (subscriberId == null) return;
    final now = _now();
    final retryUntil = _retryUntil;
    if (retryUntil != null && now.isBefore(retryUntil)) return;
    final last = _lastFetch;
    if (last != null && now.difference(last) < fetchInterval) return;
    _lastFetch = now;

    final sameDevice = _cacheSubscriberId == subscriberId;
    final response = await backend.fetch(etag: sameDevice ? _etag : null);
    if (response == null) return;
    switch (response.outcome) {
      case ApiOutcome.success:
        final raw = response.json?['messages'];
        _rawMessages = raw is List ? raw : const [];
        _messages = PusheeInAppMessage.decodeList(_rawMessages);
        _etag = response.etag;
        _cacheSubscriberId = subscriberId;
        _fetchedThisSession = true;
        await _saveCache(backend);
      case ApiOutcome.notModified:
        _fetchedThisSession = true;
      case ApiOutcome.rateLimited:
        final wait = response.retryAfter;
        if (wait != null) _retryUntil = now.add(wait);
        backend.log.debug(
          'In-app message fetch rate limited; using the cache.',
        );
      default:
        backend.log.debug(
          'In-app message fetch failed '
          '(${response.describe()}); using the cache.',
        );
    }
  }

  /// The cached list when it belongs to this device (a list cached for
  /// another subscriber is never shown).
  List<PusheeInAppMessage> get _candidates {
    final subscriberId = _backend?.subscriberId;
    if (subscriberId != null &&
        _cacheSubscriberId != null &&
        subscriberId != _cacheSubscriberId) {
      return const [];
    }
    return _messages;
  }

  // ------------------------------------------------------------ evaluation

  Future<void> evaluate(InAppMoment moment) async {
    await _loaded;
    _evaluateNow(moment);
  }

  void _evaluateNow(InAppMoment moment) {
    final backend = _backend;
    final startedAt = _sessionStartedAt;
    if (backend == null ||
        !backend.allowed ||
        !_sessionActive ||
        startedAt == null ||
        !_foreground ||
        _paused ||
        current.value != null) {
      return;
    }
    final message = InAppEvaluator.select(
      _candidates,
      InAppContext(
        now: _now(),
        moment: moment,
        triggers: _triggers,
        sessionStartedAt: startedAt,
        shownThisSession: _shownThisSession,
        localState: _state,
      ),
    );
    if (message != null) _show(backend, message);
  }

  void _scheduleSessionTimers() {
    _cancelSessionTimers();
    final startedAt = _sessionStartedAt;
    if (startedAt == null) return;
    final now = _now();
    final thresholds = <Duration>{
      for (final message in _candidates)
        for (final c in message.conditions)
          if (c is SessionTimeCondition) c.elapsed,
    };
    for (final elapsed in thresholds) {
      final due = startedAt.add(elapsed).difference(now);
      if (due <= Duration.zero) continue;
      _sessionTimers.add(
        _timer(due, () {
          if (_sessionStartedAt == startedAt) {
            unawaited(evaluate(const NoMoment()));
          }
        }),
      );
    }
  }

  void _cancelSessionTimers() {
    for (final timer in _sessionTimers) {
      timer.cancel();
    }
    _sessionTimers.clear();
  }

  // ------------------------------------------------------------ show/close

  void _show(InAppBackend backend, PusheeInAppMessage message) {
    final previous = (_state[message.id] ?? InAppShownState.none).merge(
      message.serverState,
    );
    _state[message.id] = InAppShownState(
      count: previous.count + 1,
      lastShownAt: _now(),
    );
    _shownThisSession.add(message.id);
    current.value = message;
    unawaited(_saveState(backend));
    unawaited(backend.report(message.id, 'impression'));
    final dismissAfter = message.content.dismissAfter;
    if (message.content.layout.isBanner && dismissAfter != null) {
      _dismissTimer = _timer(dismissAfter, () => dismiss(message));
    }
  }

  bool _close(PusheeInAppMessage message) {
    if (!identical(current.value, message)) return false;
    _dismissTimer?.cancel();
    _dismissTimer = null;
    current.value = null;
    return true;
  }

  /// The close button, a tap outside a modal, a swipe on a banner or
  /// `dismiss_after_seconds`: reports `dismiss`.
  void dismiss(PusheeInAppMessage message) {
    if (!_close(message)) return;
    unawaited(_backend?.report(message.id, 'dismiss'));
  }

  /// A button: reports `click`, calls the click listener, closes the
  /// message and performs the action (no extra `dismiss`).
  Future<void> buttonTapped(
    PusheeInAppMessage message,
    PusheeInAppButton button,
  ) async {
    final backend = _backend;
    if (backend == null || !_close(message)) return;
    unawaited(backend.report(message.id, 'click', buttonId: button.id));
    try {
      clickListener?.call(
        PusheeInAppClick(
          messageId: message.id,
          buttonId: button.id,
          action: button.action,
        ),
      );
    } catch (e) {
      backend.log.warning('The in-app click listener threw ${e.runtimeType}.');
    }
    await _perform(backend, button.action);
  }

  Future<void> _perform(InAppBackend backend, PusheeInAppAction action) async {
    try {
      switch (action.type) {
        case PusheeInAppActionType.dismiss:
          return;
        case PusheeInAppActionType.openUrl:
          await backend.openUrl(action.url!);
        case PusheeInAppActionType.deepLink:
          final handler = deepLinkHandler;
          if (handler != null && await handler(action.url!)) return;
          if (!await backend.openUrl(action.url!)) {
            backend.log.warning(
              'No handler for an in-app deep link; set '
              'Pushee.inAppMessages.setDeepLinkHandler.',
            );
          }
        case PusheeInAppActionType.requestPushPermission:
          await backend.requestPushPermission();
        case PusheeInAppActionType.setTag:
          await backend.setTag(action.key!, action.value!);
        case PusheeInAppActionType.trackEvent:
          await triggerEvent(action.name!);
      }
    } catch (e) {
      backend.log.warning(
        'In-app button action ${action.type.wireName} '
        'failed: ${e.runtimeType}',
      );
    }
  }

  // --------------------------------------------------------------- storage

  Future<void> _load(InAppBackend backend) async {
    try {
      final cache = await backend.read(InAppStorageKeys.cache);
      if (cache != null && cache.isNotEmpty && identical(_backend, backend)) {
        final json = jsonDecode(cache);
        if (json is Map) {
          final subscriberId = json['subscriber_id'];
          final etag = json['etag'];
          _cacheSubscriberId = subscriberId is String ? subscriberId : null;
          _etag = etag is String ? etag : null;
          _rawMessages = json['messages'];
          _messages = PusheeInAppMessage.decodeList(_rawMessages);
        }
      }
    } on FormatException {
      // A broken cache is the same as none.
    }
    try {
      final state = await backend.read(InAppStorageKeys.state);
      if (state != null && state.isNotEmpty) {
        final json = jsonDecode(state);
        final messages = json is Map ? json['messages'] : null;
        if (messages is Map) {
          final loaded = <String, InAppShownState>{
            for (final entry in messages.entries)
              if (entry.key is String)
                entry.key as String: InAppShownState.fromJson(entry.value),
          };
          // Shows counted meanwhile (before the load finished) win.
          _state = {...loaded, ..._state};
        }
      }
    } on FormatException {
      // Ignore.
    }
  }

  Future<void> _saveCache(InAppBackend backend) => backend.write(
    InAppStorageKeys.cache,
    jsonEncode({
      'subscriber_id': _cacheSubscriberId,
      'etag': _etag,
      'messages': _rawMessages,
    }),
  );

  Future<void> _saveState(InAppBackend backend) {
    if (_state.length > maxStateEntries) {
      final oldestFirst = _state.entries.toList()
        ..sort(
          (a, b) => (a.value.lastShownAt ?? DateTime(0)).compareTo(
            b.value.lastShownAt ?? DateTime(0),
          ),
        );
      for (final entry in oldestFirst.take(_state.length - maxStateEntries)) {
        _state.remove(entry.key);
      }
    }
    return backend.write(
      InAppStorageKeys.state,
      jsonEncode({
        'messages': {
          for (final entry in _state.entries) entry.key: entry.value.toJson(),
        },
      }),
    );
  }
}
