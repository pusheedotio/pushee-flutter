import 'dart:convert';
import 'dart:math';

import 'api.dart';

/// Exponential backoff with jitter: 1 s, 2 s, 4 s ... capped at 5 minutes
/// (each value jittered into its upper half).
class Backoff {
  Backoff({
    this.base = const Duration(seconds: 1),
    this.cap = const Duration(minutes: 5),
    Random? random,
  }) : _random = random ?? Random();

  final Duration base;
  final Duration cap;
  final Random _random;

  Duration delay(int attempt) {
    final exp = base.inMilliseconds * pow(2, min(attempt, 20));
    final capped = min(exp, cap.inMilliseconds).toInt();
    final half = capped ~/ 2;
    return Duration(milliseconds: half + _random.nextInt(half + 1));
  }

  /// For a 429: at least `Retry-After`, plus the jittered backoff.
  Duration forResponse(ApiResponse response, int attempt) {
    final backoff = delay(attempt);
    final retryAfter = response.retryAfter;
    if (response.outcome == ApiOutcome.rateLimited && retryAfter != null) {
      return retryAfter + backoff;
    }
    return backoff;
  }
}

/// `event` is a notification event (`POST /sdk/events`); `customEvents` is
/// a batch of up to 50 app events (`POST /sdk/devices/{id}/events`).
enum OutboxKind {
  identity,
  tags,
  event,
  customEvents,

  /// A Live Activity update token (`token` set) or its removal (`token`
  /// null), keyed by `activity_id`.
  liveActivity,

  /// A push-to-start token (`token` set) or its removal (`token` null),
  /// keyed by `activity_type`.
  pushToStart,

  /// An in-app message event (`impression`, `click`, `dismiss`). Expires
  /// like push events.
  inAppEvent;

  /// Notification and in-app message events: short-lived, no point in a late
  /// delivery.
  bool get isEvent => this == event || this == inAppEvent;
}

/// One queued request for identity, tags, events or Live Activities.
/// Persisted so it survives an app kill; notification events expire quickly
/// (no point in a late `received`), custom events after a day.
class OutboxOp {
  OutboxOp({
    required this.kind,
    required this.payload,
    required this.createdAt,
  });

  final OutboxKind kind;
  Map<String, Object?> payload;
  final DateTime createdAt;

  // In-memory recovery state, per drain.
  int attempts = 0;
  bool reregistered = false;
  bool hashRefreshed = false;

  Map<String, Object?> toJson() => {
        'kind': kind.name,
        'payload': payload,
        'created_at': createdAt.toUtc().toIso8601String(),
      };

  static OutboxOp? fromJson(Object? json) {
    if (json is! Map) return null;
    final kind = OutboxKind.values
        .where((k) => k.name == json['kind'])
        .firstOrNull;
    final payload = json['payload'];
    final createdAt = DateTime.tryParse('${json['created_at']}');
    if (kind == null || payload is! Map || createdAt == null) return null;
    return OutboxOp(
      kind: kind,
      payload: payload.cast<String, Object?>(),
      createdAt: createdAt,
    );
  }

  static String encodeAll(List<OutboxOp> ops) =>
      jsonEncode(ops.map((op) => op.toJson()).toList());

  static List<OutboxOp> decodeAll(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded.map(fromJson).whereType<OutboxOp>().toList();
    } on FormatException {
      return [];
    }
  }
}
