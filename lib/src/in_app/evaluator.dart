import 'models.dart';

/// What caused an evaluation (docs/in-app-messages.md, Triggers: moments
/// are true only in the evaluation they cause).
sealed class InAppMoment {
  const InAppMoment();
}

/// Trigger changes, `session_time` timers, coming back to the foreground.
class NoMoment extends InAppMoment {
  const NoMoment();
}

class SessionStartMoment extends InAppMoment {
  const SessionStartMoment();
}

class EventMoment extends InAppMoment {
  const EventMoment(this.name);
  final String name;
}

/// Everything one evaluation looks at.
class InAppContext {
  const InAppContext({
    required this.now,
    required this.moment,
    required this.triggers,
    required this.sessionStartedAt,
    required this.shownThisSession,
    required this.localState,
  });

  final DateTime now;
  final InAppMoment moment;
  final Map<String, Object> triggers;
  final DateTime sessionStartedAt;
  final Set<String> shownThisSession;
  final Map<String, InAppShownState> localState;
}

/// The client algorithm of docs/in-app-messages.md, step 3, without side
/// effects.
abstract final class InAppEvaluator {
  /// The message to show now, or null.
  static PusheeInAppMessage? select(
    Iterable<PusheeInAppMessage> messages,
    InAppContext context,
  ) {
    PusheeInAppMessage? best;
    for (final message in messages) {
      if (!isEligible(message, context)) continue;
      if (best == null ||
          message.priority > best.priority ||
          (message.priority == best.priority &&
              message.id.compareTo(best.id) < 0)) {
        best = message;
      }
    }
    return best;
  }

  static bool isEligible(PusheeInAppMessage message, InAppContext context) =>
      inSchedule(message, context.now) &&
      message.conditions.every((c) => holds(c, context)) &&
      frequencyAllows(
        message,
        shown: (context.localState[message.id] ?? InAppShownState.none).merge(
          message.serverState,
        ),
        shownThisSession: context.shownThisSession.contains(message.id),
        now: context.now,
      );

  static bool inSchedule(PusheeInAppMessage message, DateTime now) {
    final startsAt = message.startsAt;
    final endsAt = message.endsAt;
    if (startsAt != null && now.isBefore(startsAt)) return false;
    if (endsAt != null && !now.isBefore(endsAt)) return false;
    return true;
  }

  static bool holds(InAppCondition condition, InAppContext context) =>
      switch (condition) {
        SessionStartCondition() => context.moment is SessionStartMoment,
        EventCondition(:final name) =>
          context.moment is EventMoment &&
              (context.moment as EventMoment).name == name,
        SessionTimeCondition(:final elapsed) =>
          context.now.difference(context.sessionStartedAt) >= elapsed,
        TriggerCondition() => triggerHolds(condition, context.triggers),
      };

  static bool triggerHolds(
    TriggerCondition condition,
    Map<String, Object> triggers,
  ) {
    final local = triggers[condition.key];
    switch (condition.op) {
      case InAppTriggerOp.exists:
        return local != null;
      case InAppTriggerOp.eq:
        return local != null &&
            asComparableString(local) == asComparableString(condition.value);
      case InAppTriggerOp.neq:
        return local == null ||
            asComparableString(local) != asComparableString(condition.value);
      case InAppTriggerOp.gt:
      case InAppTriggerOp.lt:
        final a = asNumber(local);
        final b = asNumber(condition.value);
        if (a == null || b == null) return false;
        return condition.op == InAppTriggerOp.gt ? a > b : a < b;
    }
  }

  static bool frequencyAllows(
    PusheeInAppMessage message, {
    required InAppShownState shown,
    required bool shownThisSession,
    required DateTime now,
  }) {
    final frequency = message.frequency;
    final maxTimes = frequency.maxTimes;
    if (maxTimes != null && shown.count >= maxTimes) return false;
    switch (frequency.type) {
      case InAppFrequencyType.once:
        return shown.count == 0;
      case InAppFrequencyType.everySession:
        return !shownThisSession;
      case InAppFrequencyType.interval:
        final last = shown.lastShownAt;
        final interval = frequency.interval;
        return last == null ||
            interval == null ||
            now.difference(last) >= interval;
    }
  }

  /// `eq` / `neq` compare as strings: a number in its shortest decimal form
  /// (`7`, `7.5`; `7.0` becomes `7`), a boolean as `true` / `false`.
  static String? asComparableString(Object? value) {
    if (value == null) return null;
    if (value is num) {
      if (value is int) return '$value';
      if (value.isFinite &&
          value == value.truncateToDouble() &&
          value.abs() < 1e15) {
        return '${value.toInt()}';
      }
      return '$value';
    }
    return '$value';
  }

  static final _numeric = RegExp(r'^-?[0-9]+(\.[0-9]+)?$');

  /// `gt` / `lt`: a number, or a string matching `-?[0-9]+(\.[0-9]+)?`.
  /// Anything else never matches.
  static num? asNumber(Object? value) {
    if (value is num) return value.isFinite ? value : null;
    if (value is String && _numeric.hasMatch(value)) return num.parse(value);
    return null;
  }
}
