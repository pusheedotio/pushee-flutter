import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pushee/pushee.dart';

/// Regression: a login/logout (ownerChanged) while the first refresh is in
/// flight leaves isLoading stuck at true, so PusheeInbox shows its spinner forever.
class _SlowSource implements PusheeInboxSource {
  final pending = <Completer<PusheeInboxPage>>[];
  @override
  Future<PusheeInboxPage> list({
    int? limit,
    String? cursor,
    bool unreadOnly = false,
  }) {
    final c = Completer<PusheeInboxPage>();
    pending.add(c);
    return c.future;
  }

  @override
  Future<int> unreadCount() async => 0;
  @override
  Future<PusheeInboxMessage> markRead(String messageId) =>
      throw UnimplementedError();
  @override
  Future<PusheeInboxMessage> markUnread(String messageId) =>
      throw UnimplementedError();
  @override
  Future<int> markAllRead() async => 0;
  @override
  Future<void> delete(String messageId) async {}
}

void main() {
  test(
    'ownerChanged during the first refresh does not leave isLoading stuck',
    () async {
      final source = _SlowSource();
      final c = PusheeInboxController(source);
      final first = c.refresh(); // PusheeInbox.initState -> _loadIfNeeded
      expect(c.isLoading, isTrue);
      final owner = c
          .ownerChanged(); // Pushee.login(...) while the request is in flight
      const page = PusheeInboxPage(
        messages: [],
        nextCursor: null,
        unreadCount: 0,
      );
      source.pending.first.complete(page);
      await first;
      await Future<void>.delayed(Duration.zero);
      for (final p in source.pending.skip(1)) {
        if (!p.isCompleted) p.complete(page);
      }
      await owner;
      expect(
        c.isLoading,
        isFalse,
        reason: 'the stale refresh never resets _isLoading',
      );
    },
  );

  test(
    'ownerChanged after a failed first load reloads for a mounted inbox',
    () async {
      final source = _SlowSource();
      final c = PusheeInboxController(source)
        ..addListener(() {}); // PusheeInbox is mounted
      // First load before registration/consent fails like _inboxCall does (notRegistered).
      c.refresh().ignore();
      source.pending.first.completeError(
        const PusheeInboxException(PusheeInboxErrorKind.notRegistered),
      );
      await Future<void>.delayed(Duration.zero);
      expect(c.error, isNotNull);
      final owner = c.ownerChanged(); // Pushee.login(...)
      await Future<void>.delayed(Duration.zero);
      final stuckSpinner =
          c.messages.isEmpty && !c.hasLoaded && c.error == null && !c.isLoading;
      expect(
        stuckSpinner,
        isFalse,
        reason: 'PusheeInbox would show its spinner forever',
      );
      for (final p in source.pending.skip(1)) {
        p.complete(
          const PusheeInboxPage(messages: [], nextCursor: null, unreadCount: 0),
        );
      }
      await owner;
      expect(c.hasLoaded, isTrue);
    },
  );
}
