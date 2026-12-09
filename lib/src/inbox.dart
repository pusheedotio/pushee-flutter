import 'dart:async';

import 'package:flutter/foundation.dart';

/// One Message Center (inbox) message, as
/// `GET /api/v1/sdk/devices/{id}/inbox` returns it.
@immutable
class PusheeInboxMessage {
  const PusheeInboxMessage({
    required this.id,
    required this.notificationId,
    required this.title,
    this.body,
    this.imageUrl,
    this.data,
    required this.read,
    this.readAt,
    required this.createdAt,
  });

  /// The inbox message id (lowercase ULID). Use it for [PusheeInboxController.markRead],
  /// [PusheeInboxController.markUnread] and [PusheeInboxController.delete].
  final String id;

  /// The Pushee notification id (the same id as in the push payload).
  final String notificationId;

  /// Rendered for this recipient (localization and merge tags applied).
  final String title;
  final String? body;

  /// An https image URL, when the notification has one.
  final Uri? imageUrl;

  /// The notification's `data` object (for example `deep_link`), or null.
  final Map<String, Object?>? data;
  final bool read;
  final DateTime? readAt;
  final DateTime createdAt;

  /// `data['deep_link']` when it is a string.
  String? get deepLink {
    final link = data?['deep_link'];
    return link is String ? link : null;
  }

  /// Parses one message object of the wire contract. Unknown fields are
  /// ignored. Returns null when a required field (`id`, `notification`,
  /// `title`, `created_at`) is missing or malformed.
  static PusheeInboxMessage? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final notification = json['notification'];
    final title = json['title'];
    final created = _date(json['created_at']);
    if (id is! String ||
        id.isEmpty ||
        notification is! String ||
        title is! String ||
        created == null) {
      return null;
    }
    final body = json['body'];
    final image = json['image_url'];
    final imageUri = image is String ? Uri.tryParse(image) : null;
    final data = json['data'];
    final read = json['read'];
    return PusheeInboxMessage(
      id: id,
      notificationId: notification,
      title: title,
      body: body is String ? body : null,
      imageUrl: imageUri != null && imageUri.isScheme('https')
          ? imageUri
          : null,
      data: data is Map
          ? Map<String, Object?>.unmodifiable(data.cast<String, Object?>())
          : null,
      read: read == true,
      readAt: _date(json['read_at']),
      createdAt: created,
    );
  }

  /// A copy with the read state changed (used for optimistic updates).
  PusheeInboxMessage copyWithRead(bool read, {DateTime? at}) =>
      PusheeInboxMessage(
        id: id,
        notificationId: notificationId,
        title: title,
        body: body,
        imageUrl: imageUrl,
        data: data,
        read: read,
        readAt: read ? (readAt ?? at ?? DateTime.now().toUtc()) : null,
        createdAt: createdAt,
      );

  static DateTime? _date(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toUtc() : null;

  @override
  bool operator ==(Object other) =>
      other is PusheeInboxMessage &&
      other.id == id &&
      other.read == read &&
      other.readAt == readAt &&
      other.title == title &&
      other.body == body &&
      other.imageUrl == imageUrl &&
      other.createdAt == createdAt &&
      other.notificationId == notificationId &&
      mapEquals(other.data, data);

  @override
  int get hashCode => Object.hash(id, read, readAt, title, body, createdAt);

  @override
  String toString() => 'PusheeInboxMessage($id, read: $read)';
}

/// One page of the inbox.
@immutable
class PusheeInboxPage {
  const PusheeInboxPage({
    required this.messages,
    required this.nextCursor,
    required this.unreadCount,
  });

  /// Newest first.
  final List<PusheeInboxMessage> messages;

  /// Pass to the next `list` call; null on the last page.
  final String? nextCursor;

  /// Unread messages in the whole inbox (not only this page).
  final int unreadCount;

  /// Parses `{"data": [...], "next_cursor": ..., "unread_count": n}`.
  /// Malformed messages are skipped. Returns null when `data` is missing.
  static PusheeInboxPage? tryParse(Map<String, Object?>? json) {
    final data = json?['data'];
    if (data is! List) return null;
    final next = json!['next_cursor'];
    final unread = json['unread_count'];
    return PusheeInboxPage(
      messages: [for (final item in data) ?PusheeInboxMessage.tryParse(item)],
      nextCursor: next is String && next.isNotEmpty ? next : null,
      unreadCount: unread is int && unread > 0 ? unread : 0,
    );
  }
}

/// Why an inbox call failed.
enum PusheeInboxErrorKind {
  /// The device has no subscriber id yet (or privacy consent is missing).
  notRegistered,

  /// No connection or timeout, after retries.
  network,

  /// 5xx, after retries.
  server,

  /// 429, after retries.
  rateLimited,

  /// 401 even after registering again.
  unauthenticated,

  /// 404: unknown, deleted or another owner's message.
  notFound,

  /// 422: invalid `limit` or `cursor`.
  invalid,

  /// Another 4xx.
  clientError,

  /// The answer could not be read.
  invalidResponse,
}

/// Thrown by the inbox calls. Never contains secrets or tokens.
class PusheeInboxException implements Exception {
  const PusheeInboxException(this.kind, {this.status, this.message});

  final PusheeInboxErrorKind kind;
  final int? status;

  /// The server's `message`, when it sent one.
  final String? message;

  /// Whether trying again later may help (network, 5xx, 429).
  bool get isTransient =>
      kind == PusheeInboxErrorKind.network ||
      kind == PusheeInboxErrorKind.server ||
      kind == PusheeInboxErrorKind.rateLimited;

  @override
  String toString() =>
      'PusheeInboxException(${kind.name}'
      '${status == null ? '' : ', HTTP $status'}'
      '${message == null ? '' : ', "$message"'})';
}

/// The six inbox calls of the wire contract. [PusheeInboxController] works
/// on top of it; implement it to feed the [PusheeInboxController] (and the
/// `PusheeInbox` widget) from a fake in tests.
abstract interface class PusheeInboxSource {
  Future<PusheeInboxPage> list({
    int? limit,
    String? cursor,
    bool unreadOnly = false,
  });
  Future<int> unreadCount();
  Future<PusheeInboxMessage> markRead(String messageId);
  Future<PusheeInboxMessage> markUnread(String messageId);

  /// Returns the new unread count (0).
  Future<int> markAllRead();

  /// Deleting an unknown or already deleted message completes normally.
  Future<void> delete(String messageId);
}

/// The Message Center of this device's owner: the signed-in,
/// identity-verified user (shared by all their devices), otherwise this
/// device. Get it with `Pushee.inbox`.
///
/// - The contract calls ([list], [fetchUnreadCount], [markRead],
///   [markUnread], [markAllRead], [delete]) throw [PusheeInboxException].
///   They are retried like the other device calls (network, 5xx, 429 with
///   backoff; a 401 registers again once) but never queued.
/// - Observable state for UI: [messages], [unreadCount] (also as the
///   [unreadCountListenable] for a badge), [isLoading], [hasMore], [error].
///   Listen to the controller (it is a [ChangeNotifier]).
///
/// The unread count is refreshed when the app resumes and when a push
/// arrives in the foreground, once `Pushee.inbox` has been used.
class PusheeInboxController extends ChangeNotifier {
  PusheeInboxController(this.source, {int pageSize = defaultPageSize})
    : _pageSize = pageSize.clamp(1, maxPageSize);

  static const defaultPageSize = 20;
  static const maxPageSize = 50;

  final PusheeInboxSource source;
  final int _pageSize;
  final ValueNotifier<int> _unread = ValueNotifier(0);

  List<PusheeInboxMessage> _messages = const [];
  String? _nextCursor;
  bool _isLoading = false;
  bool _isLoadingMore = false;
  bool _hasLoaded = false;
  PusheeInboxException? _error;
  int _generation = 0;
  bool _disposed = false;

  /// Messages per page for [refresh] / [loadMore].
  int get pageSize => _pageSize;

  /// The loaded messages, newest first.
  List<PusheeInboxMessage> get messages => _messages;

  /// Unread messages in the whole inbox.
  int get unreadCount => _unread.value;

  /// [unreadCount] as a listenable, e.g. for a badge with
  /// `ValueListenableBuilder`.
  ValueListenable<int> get unreadCountListenable => _unread;

  /// True while [refresh] loads the first page.
  bool get isLoading => _isLoading;

  /// True while [loadMore] loads the next page.
  bool get isLoadingMore => _isLoadingMore;

  /// True once the first page was loaded successfully.
  bool get hasLoaded => _hasLoaded;

  /// Whether [loadMore] can load another page.
  bool get hasMore => _nextCursor != null;

  /// The error of the last failed [refresh] / [loadMore]; cleared by the
  /// next success.
  PusheeInboxException? get error => _error;

  // ------------------------------------------------------------------ API

  /// One page, newest first. [cursor] is [PusheeInboxPage.nextCursor] of the
  /// previous page; [limit] 1 to 50. Updates [unreadCount]; does not change
  /// [messages].
  Future<PusheeInboxPage> list({
    int? limit,
    String? cursor,
    bool unreadOnly = false,
  }) async {
    if (limit != null && (limit < 1 || limit > maxPageSize)) {
      throw ArgumentError.value(limit, 'limit', 'must be 1 to $maxPageSize');
    }
    final page = await source.list(
      limit: limit,
      cursor: cursor,
      unreadOnly: unreadOnly,
    );
    _setUnread(page.unreadCount);
    return page;
  }

  /// Fetches the unread count and updates [unreadCount].
  Future<int> fetchUnreadCount() async {
    final count = await source.unreadCount();
    _setUnread(count);
    return count;
  }

  /// Marks a message read (idempotent). The local state changes at once and
  /// is restored if the call fails.
  Future<PusheeInboxMessage> markRead(String messageId) =>
      _setRead(messageId, true);

  /// Marks a message unread again (idempotent).
  Future<PusheeInboxMessage> markUnread(String messageId) =>
      _setRead(messageId, false);

  /// Marks every message read.
  Future<void> markAllRead() async {
    final previous = (_messages, unreadCount);
    final now = DateTime.now().toUtc();
    _messages = [
      for (final m in _messages) m.read ? m : m.copyWithRead(true, at: now),
    ];
    _unreadValue = 0;
    _notify();
    try {
      _setUnread(await source.markAllRead());
    } catch (_) {
      _messages = previous.$1;
      _unreadValue = previous.$2;
      _notify();
      rethrow;
    }
  }

  /// Deletes a message. Deleting an unknown or already deleted message is
  /// not an error.
  Future<void> delete(String messageId) async {
    final index = _messages.indexWhere((m) => m.id == messageId);
    final removed = index >= 0 ? _messages[index] : null;
    if (removed != null) {
      _messages = [..._messages]..removeAt(index);
      if (!removed.read) _unreadValue = (unreadCount - 1);
      _notify();
    }
    try {
      await source.delete(messageId);
    } catch (_) {
      if (removed != null && !_messages.any((m) => m.id == messageId)) {
        _messages = [..._messages]
          ..insert(index.clamp(0, _messages.length), removed);
        if (!removed.read) _unreadValue = unreadCount + 1;
        _notify();
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------- state

  /// Loads the first page again (pull-to-refresh). Errors go to [error];
  /// never throws.
  Future<void> refresh() async {
    final generation = ++_generation;
    _isLoading = true;
    _notify();
    try {
      final page = await list(limit: _pageSize);
      if (generation != _generation) return;
      _messages = List.unmodifiable(page.messages);
      _nextCursor = page.nextCursor;
      _hasLoaded = true;
      _error = null;
    } on PusheeInboxException catch (e) {
      if (generation != _generation) return;
      _error = e;
    } finally {
      if (generation == _generation) {
        _isLoading = false;
        _notify();
      }
    }
  }

  /// Loads the next page (infinite scroll). Does nothing while a page is
  /// loading or when there is none.
  Future<void> loadMore() async {
    final cursor = _nextCursor;
    if (cursor == null || _isLoading || _isLoadingMore) return;
    final generation = _generation;
    _isLoadingMore = true;
    _notify();
    try {
      final page = await list(limit: _pageSize, cursor: cursor);
      if (generation != _generation) return;
      final known = {for (final m in _messages) m.id};
      _messages = List.unmodifiable([
        ..._messages,
        ...page.messages.where((m) => !known.contains(m.id)),
      ]);
      _nextCursor = page.nextCursor;
      _error = null;
    } on PusheeInboxException catch (e) {
      if (generation != _generation) return;
      _error = e;
    } finally {
      _isLoadingMore = false;
      _notify();
    }
  }

  /// For the resume / push-received triggers: failures (not registered
  /// yet, offline) are ignored.
  Future<void> refreshUnreadCountQuietly() async {
    try {
      await fetchUnreadCount();
    } on PusheeInboxException {
      // Not registered yet or offline: the next trigger tries again.
    }
  }

  /// The device's owner changed (login / logout): drop what is shown and
  /// load again.
  Future<void> ownerChanged() async {
    _generation++;
    // A refresh / loadMore still in flight belongs to the old generation: its
    // `finally` no longer resets these flags, so reset them here (otherwise
    // PusheeInbox keeps its spinner forever) and load again if one was running.
    final wasLoading = _isLoading;
    _isLoading = false;
    _isLoadingMore = false;
    _messages = const [];
    _nextCursor = null;
    _error = null;
    final wasLoaded = _hasLoaded;
    _hasLoaded = false;
    _notify();
    // A mounted PusheeInbox (a listener) only loads in initState: without a
    // reload here it would show its spinner forever (not loaded, no error).
    if (wasLoaded || wasLoading || hasListeners) {
      await refresh();
    } else {
      await refreshUnreadCountQuietly();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _unread.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------- helpers

  Future<PusheeInboxMessage> _setRead(String messageId, bool read) async {
    final index = _messages.indexWhere((m) => m.id == messageId);
    final previous = index >= 0 ? _messages[index] : null;
    if (previous != null && previous.read != read) {
      _replace(messageId, previous.copyWithRead(read));
      _unreadValue = (unreadCount + (read ? -1 : 1));
      _notify();
    }
    try {
      final updated = read
          ? await source.markRead(messageId)
          : await source.markUnread(messageId);
      _replace(messageId, updated);
      _notify();
      return updated;
    } catch (_) {
      if (previous != null && previous.read != read) {
        _replace(messageId, previous);
        _unreadValue = (unreadCount + (read ? 1 : -1));
        _notify();
      }
      rethrow;
    }
  }

  void _replace(String id, PusheeInboxMessage message) {
    final index = _messages.indexWhere((m) => m.id == id);
    if (index < 0) return;
    _messages = List.unmodifiable([..._messages]..[index] = message);
  }

  void _setUnread(int count) {
    _unreadValue = count;
    _notify();
  }

  set _unreadValue(int count) {
    if (!_disposed) _unread.value = count < 0 ? 0 : count;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}
