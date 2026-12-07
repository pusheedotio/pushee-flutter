// The client algorithm of docs/in-app-messages.md (Triggers, Frequency,
// step 3), as a pure function.
import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/src/in_app/evaluator.dart';
import 'package:pushee/src/in_app/models.dart';

final now = DateTime.utc(2026, 11, 2, 12);
const content = PusheeInAppContent(
  layout: PusheeInAppLayout.modal,
  title: 'Hi',
);

PusheeInAppMessage message(
  String id, {
  List<InAppCondition> conditions = const [SessionStartCondition()],
  InAppFrequency frequency = const InAppFrequency(
    InAppFrequencyType.everySession,
  ),
  int priority = 0,
  DateTime? startsAt,
  DateTime? endsAt,
  InAppShownState server = InAppShownState.none,
}) => PusheeInAppMessage(
  id: id,
  content: content,
  conditions: conditions,
  frequency: frequency,
  priority: priority,
  startsAt: startsAt,
  endsAt: endsAt,
  serverState: server,
);

InAppContext ctx({
  InAppMoment moment = const SessionStartMoment(),
  Map<String, Object> triggers = const {},
  Duration inSession = Duration.zero,
  Set<String> shownThisSession = const {},
  Map<String, InAppShownState> local = const {},
}) => InAppContext(
  now: now,
  moment: moment,
  triggers: triggers,
  sessionStartedAt: now.subtract(inSession),
  shownThisSession: shownThisSession,
  localState: local,
);

bool trigger(InAppTriggerOp op, Object? expected, Object? local) =>
    InAppEvaluator.triggerHolds(TriggerCondition('k', op, expected), {
      'k': ?local,
    });

void main() {
  group('trigger conditions', () {
    test('eq / neq compare string forms; numbers in shortest decimal form', () {
      expect(trigger(InAppTriggerOp.eq, '7', 7), isTrue);
      expect(trigger(InAppTriggerOp.eq, 7, '7'), isTrue);
      expect(trigger(InAppTriggerOp.eq, 7, 7.0), isTrue);
      expect(trigger(InAppTriggerOp.eq, '7', 7.0), isTrue);
      expect(trigger(InAppTriggerOp.eq, '7.5', 7.5), isTrue);
      expect(trigger(InAppTriggerOp.eq, '7.0', 7), isFalse);
      expect(trigger(InAppTriggerOp.eq, 'true', true), isTrue);
      expect(trigger(InAppTriggerOp.eq, true, 'true'), isTrue);
      expect(trigger(InAppTriggerOp.eq, 'Gold', 'gold'), isFalse);
      expect(trigger(InAppTriggerOp.eq, 'x', null), isFalse);
      expect(trigger(InAppTriggerOp.neq, 'x', 'y'), isTrue);
      expect(trigger(InAppTriggerOp.neq, 7, '7'), isFalse);
      // neq also holds when the key is not set.
      expect(trigger(InAppTriggerOp.neq, 'x', null), isTrue);
    });

    test('gt / lt compare numerically; non-numbers never match', () {
      expect(trigger(InAppTriggerOp.gt, 4, 5), isTrue);
      expect(trigger(InAppTriggerOp.gt, 4, '5'), isTrue);
      expect(trigger(InAppTriggerOp.gt, '4.5', 4.6), isTrue);
      expect(trigger(InAppTriggerOp.gt, 4, 4), isFalse);
      expect(trigger(InAppTriggerOp.lt, 4, -1), isTrue);
      expect(trigger(InAppTriggerOp.lt, 4, '-1'), isTrue);
      expect(trigger(InAppTriggerOp.gt, 4, 'abc'), isFalse);
      expect(trigger(InAppTriggerOp.gt, 4, '5e3'), isFalse);
      expect(trigger(InAppTriggerOp.gt, 4, '.5'), isFalse);
      expect(trigger(InAppTriggerOp.gt, 0, true), isFalse);
      expect(trigger(InAppTriggerOp.lt, 'x', 1), isFalse);
      expect(trigger(InAppTriggerOp.gt, 4, null), isFalse);
    });

    test('exists', () {
      expect(trigger(InAppTriggerOp.exists, null, false), isTrue);
      expect(trigger(InAppTriggerOp.exists, null, null), isFalse);
    });
  });

  group('moments and states', () {
    test('session_start holds only in the session start evaluation', () {
      final m = message('a');
      expect(InAppEvaluator.select([m], ctx()), m);
      expect(InAppEvaluator.select([m], ctx(moment: const NoMoment())), isNull);
      expect(
        InAppEvaluator.select([m], ctx(moment: const EventMoment('x'))),
        isNull,
      );
    });

    test('event holds only in the evaluation of that event name', () {
      final m = message(
        'a',
        conditions: [const EventCondition('checkout_done')],
      );
      expect(
        InAppEvaluator.select([
          m,
        ], ctx(moment: const EventMoment('checkout_done'))),
        m,
      );
      expect(
        InAppEvaluator.select([
          m,
        ], ctx(moment: const EventMoment('Checkout_done'))),
        isNull,
      );
      expect(InAppEvaluator.select([m], ctx()), isNull);
    });

    test('states only: evaluated at every point, all must hold', () {
      final m = message(
        'a',
        conditions: [
          const TriggerCondition('level', InAppTriggerOp.gt, 4),
          const SessionTimeCondition(Duration(seconds: 30)),
        ],
      );
      expect(
        InAppEvaluator.select(
          [m],
          ctx(
            moment: const NoMoment(),
            triggers: {'level': 5},
            inSession: const Duration(seconds: 30),
          ),
        ),
        m,
      );
      expect(
        InAppEvaluator.select(
          [m],
          ctx(
            moment: const NoMoment(),
            triggers: {'level': 5},
            inSession: const Duration(seconds: 29),
          ),
        ),
        isNull,
      );
      expect(
        InAppEvaluator.select(
          [m],
          ctx(
            moment: const EventMoment('x'),
            triggers: {'level': 3},
            inSession: const Duration(hours: 1),
          ),
        ),
        isNull,
      );
    });
  });

  group('frequency', () {
    test('once: never again after one impression, local or server', () {
      final m = message(
        'a',
        frequency: const InAppFrequency(InAppFrequencyType.once),
      );
      expect(InAppEvaluator.select([m], ctx()), m);
      expect(
        InAppEvaluator.select([
          m,
        ], ctx(local: {'a': InAppShownState(count: 1, lastShownAt: now)})),
        isNull,
      );
      final shownOnServer = message(
        'a',
        frequency: const InAppFrequency(InAppFrequencyType.once),
        server: const InAppShownState(count: 1),
      );
      expect(InAppEvaluator.select([shownOnServer], ctx()), isNull);
    });

    test('every_session: once per session, capped by max_times', () {
      final m = message(
        'a',
        frequency: const InAppFrequency(
          InAppFrequencyType.everySession,
          maxTimes: 2,
        ),
      );
      expect(InAppEvaluator.select([m], ctx(shownThisSession: {'a'})), isNull);
      expect(
        InAppEvaluator.select([
          m,
        ], ctx(local: {'a': const InAppShownState(count: 1)})),
        m,
      );
      expect(
        InAppEvaluator.select([
          m,
        ], ctx(local: {'a': const InAppShownState(count: 2)})),
        isNull,
      );
    });

    test(
      'interval uses max(local, server): the larger count, the later time',
      () {
        final m = message(
          'a',
          frequency: const InAppFrequency(
            InAppFrequencyType.interval,
            interval: Duration(hours: 24),
            maxTimes: 3,
          ),
          server: InAppShownState(
            count: 1,
            lastShownAt: now.subtract(const Duration(hours: 2)),
          ),
        );
        expect(InAppEvaluator.select([m], ctx()), isNull);
        final older = message(
          'a',
          frequency: const InAppFrequency(
            InAppFrequencyType.interval,
            interval: Duration(hours: 24),
            maxTimes: 3,
          ),
          server: InAppShownState(
            count: 1,
            lastShownAt: now.subtract(const Duration(hours: 25)),
          ),
        );
        expect(InAppEvaluator.select([older], ctx()), older);
        // Local knows a newer impression the server has not seen yet.
        expect(
          InAppEvaluator.select(
            [older],
            ctx(
              local: {
                'a': InAppShownState(
                  count: 1,
                  lastShownAt: now.subtract(const Duration(hours: 1)),
                ),
              },
            ),
          ),
          isNull,
        );
        // The count cap uses the larger count.
        expect(
          InAppEvaluator.select(
            [older],
            ctx(
              local: {
                'a': InAppShownState(
                  count: 3,
                  lastShownAt: now.subtract(const Duration(days: 9)),
                ),
              },
            ),
          ),
          isNull,
        );
      },
    );
  });

  test('schedule window: starts_at inclusive, ends_at exclusive', () {
    expect(
      InAppEvaluator.select([message('a', startsAt: now)], ctx()),
      isNotNull,
    );
    expect(
      InAppEvaluator.select([
        message('a', startsAt: now.add(const Duration(seconds: 1))),
      ], ctx()),
      isNull,
    );
    expect(InAppEvaluator.select([message('a', endsAt: now)], ctx()), isNull);
    expect(
      InAppEvaluator.select([
        message('a', endsAt: now.add(const Duration(seconds: 1))),
      ], ctx()),
      isNotNull,
    );
  });

  test('highest priority wins; ties go to the smallest id', () {
    final low = message('a', priority: 1);
    final high = message('z', priority: 5);
    final tie = message('m', priority: 5);
    expect(InAppEvaluator.select([low, high, tie], ctx()), tie);
    expect(InAppEvaluator.select([low, high], ctx()), high);
  });
}
