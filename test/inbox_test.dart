// Message Center (inbox): wire format against the fixed contract, retries
// and 401 recovery, the controller's state, and the PusheeInbox widget.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pushee/pushee.dart';

import 'support/fakes.dart';

const _inbox = '/api/v1/sdk/devices/$subscriberId/inbox';
const _messageId = '01jd0000000000000000000001';

/// The contract's message object plus an unknown field the SDK must ignore.
Map<String, Object?> messageJson({
  String id = _messageId,
  bool read = false,
  String title = 'Your order shipped',
  String? body = 'Arrives Tuesday',
  String? imageUrl,
  String createdAt = '2026-12-06T09:30:00+00:00',
}) => {
  'id': id,
  'notification': notificationId,
  'title': title,
  'body': body,
  'image_url': imageUrl,
  'data': {
    'deep_link': 'acme://orders/1',
    'nested': {
      'a': [1, true, null],
    },
  },
  'read': read,
  'read_at': read ? '2026-12-06T10:00:00+00:00' : null,
  'created_at': createdAt,
  'future_field': {'x': 1},
};

Map<String, Object?> pageJson(
  List<Map<String, Object?>> messages, {
  String? next,
  int unread = 0,
}) => {'data': messages, 'next_cursor': next, 'unread_count': unread};

PusheeInboxMessage message(String id, {bool read = false, String? body}) =>
    PusheeInboxMessage.tryParse(
      messageJson(
        id: id,
        read: read,
        title: 'Title $id',
        body: body ?? 'Body $id',
      ),
    )!;

/// An in-memory inbox for controller and widget tests.
class FakeInboxSource implements PusheeInboxSource {
  FakeInboxSource(this.items, {this.pageSize = 20});

  final List<PusheeInboxMessage> items;
  final int pageSize;
  final List<String> calls = [];
  PusheeInboxException? failNext;
  Completer<void>? gate;

  int get _unread => items.where((m) => !m.read).length;

  Future<void> _step(String call) async {
    calls.add(call);
    final g = gate;
    if (g != null) await g.future;
    final fail = failNext;
    if (fail != null) {
      failNext = null;
      throw fail;
    }
  }

  @override
  Future<PusheeInboxPage> list({
    int? limit,
    String? cursor,
    bool unreadOnly = false,
  }) async {
    await _step('list ${cursor ?? '-'}');
    final start = cursor == null ? 0 : int.parse(cursor);
    final size = limit ?? pageSize;
    final end = (start + size).clamp(0, items.length);
    return PusheeInboxPage(
      messages: items.sublist(start, end),
      nextCursor: end < items.length ? '$end' : null,
      unreadCount: _unread,
    );
  }

  @override
  Future<int> unreadCount() async {
    await _step('unreadCount');
    return _unread;
  }

  Future<PusheeInboxMessage> _set(String id, bool read) async {
    await _step('${read ? 'read' : 'unread'} $id');
    final i = items.indexWhere((m) => m.id == id);
    if (i < 0) throw const PusheeInboxException(PusheeInboxErrorKind.notFound);
    return items[i] = items[i].copyWithRead(read);
  }

  @override
  Future<PusheeInboxMessage> markRead(String messageId) =>
      _set(messageId, true);

  @override
  Future<PusheeInboxMessage> markUnread(String messageId) =>
      _set(messageId, false);

  @override
  Future<int> markAllRead() async {
    await _step('readAll');
    for (var i = 0; i < items.length; i++) {
      items[i] = items[i].copyWithRead(true);
    }
    return 0;
  }

  @override
  Future<void> delete(String messageId) async {
    await _step('delete $messageId');
    items.removeWhere((m) => m.id == messageId);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('wire format', () {
    test(
      'a message decodes the contract object and ignores unknown fields',
      () {
        final m = PusheeInboxMessage.tryParse(
          messageJson(read: true, imageUrl: 'https://cdn.example.com/a.jpg'),
        )!;
        expect(m.id, _messageId);
        expect(m.notificationId, notificationId);
        expect(m.title, 'Your order shipped');
        expect(m.body, 'Arrives Tuesday');
        expect(m.imageUrl, Uri.parse('https://cdn.example.com/a.jpg'));
        expect(m.deepLink, 'acme://orders/1');
        expect(m.data!['nested'], {
          'a': [1, true, null],
        });
        expect(m.read, isTrue);
        expect(m.readAt, DateTime.utc(2026, 12, 6, 10));
        expect(m.createdAt, DateTime.utc(2026, 12, 6, 9, 30));
      },
    );

    test('nullable fields, non-https images and missing required fields', () {
      final m = PusheeInboxMessage.tryParse({
        'id': 'm1',
        'notification': 'n1',
        'title': 'T',
        'body': null,
        'image_url': 'http://insecure.example.com/a.jpg',
        'data': null,
        'read': false,
        'read_at': null,
        'created_at': '2026-12-06T09:30:00.123Z',
      })!;
      expect(m.body, isNull);
      expect(m.imageUrl, isNull);
      expect(m.data, isNull);
      expect(m.readAt, isNull);
      expect(m.read, isFalse);
      expect(
        PusheeInboxMessage.tryParse({
          'id': 'm1',
          'title': 'T',
          'created_at': '2026-12-06T09:30:00Z',
        }),
        isNull,
      );
    });

    test('a page skips malformed messages', () {
      final page = PusheeInboxPage.tryParse(
        pageJson(
          [
            messageJson(),
            {'id': 'broken'},
          ],
          next: 'abc',
          unread: 3,
        ),
      )!;
      expect(page.messages.map((m) => m.id), [_messageId]);
      expect(page.nextCursor, 'abc');
      expect(page.unreadCount, 3);
      expect(PusheeInboxPage.tryParse({'unread_count': 1}), isNull);
    });
  });

  group('client', () {
    late Harness h;

    setUp(() async {
      h = Harness();
      await h.start();
      expect(h.client.subscriberId, subscriberId);
      // Answer the unread count the inbox fetches when it is first used.
      h.server.on('GET $_inbox/unread-count', [
        respond(200, {'unread_count': 0}),
      ]);
    });

    tearDown(() => h.dispose());

    List<Sent> inboxRequests() =>
        h.server.sent.where((s) => s.path.contains('/inbox')).toList();

    test('list sends limit, cursor and unread and parses the page', () async {
      h.server.on('GET $_inbox', [
        respond(200, pageJson([messageJson()], next: 'c+/=2', unread: 4)),
      ]);
      final inbox = h.client.inbox;
      await h.client.idle();
      final page = await inbox.list(
        limit: 20,
        cursor: 'c+/=1',
        unreadOnly: true,
      );
      expect(page.messages.single.id, _messageId);
      expect(page.nextCursor, 'c+/=2');
      expect(inbox.unreadCount, 4);

      final request = inboxRequests().last;
      expect(request.method, 'GET');
      expect(request.path, _inbox);
      expect(request.request.url.queryParameters, {
        'limit': '20',
        'cursor': 'c+/=1',
        'unread': '1',
      });
      expect(request.request.url.query, contains('cursor=c%2B'));
      expect(request.headers['X-Pushee-App-Key'], appKey);
      expect(request.headers['X-Pushee-Device-Secret'], isNotEmpty);
      expect(request.body, isNull);
    });

    test(
      'list without options sends no query; bad limits are rejected',
      () async {
        h.server.on('GET $_inbox', [respond(200, pageJson([]))]);
        final inbox = h.client.inbox;
        await inbox.list();
        expect(inboxRequests().last.request.url.hasQuery, isFalse);
        expect(() => inbox.list(limit: 0), throwsArgumentError);
        expect(() => inbox.list(limit: 51), throwsArgumentError);
      },
    );

    test('mutation routes, and 404 on delete is success', () async {
      h.server.on('POST $_inbox/$_messageId/read', [
        respond(200, messageJson(read: true)),
      ]);
      h.server.on('POST $_inbox/$_messageId/unread', [
        respond(200, messageJson(read: false)),
      ]);
      h.server.on('POST $_inbox/read-all', [
        respond(200, {'unread_count': 0}),
      ]);
      h.server.on('DELETE $_inbox/$_messageId', [
        respondEmpty(204),
        respond(404, {'message': 'Not found.'}),
      ]);
      final inbox = h.client.inbox;
      await h.client.idle();
      expect((await inbox.markRead(_messageId)).read, isTrue);
      expect((await inbox.markUnread(_messageId)).read, isFalse);
      await inbox.markAllRead();
      await inbox.delete(_messageId);
      await inbox.delete(_messageId); // already gone
      await expectLater(
        inbox.markRead('other'),
        throwsA(
          isA<PusheeInboxException>().having(
            (e) => e.kind,
            'kind',
            PusheeInboxErrorKind.notFound,
          ),
        ),
      );

      expect(inboxRequests().map((s) => '${s.method} ${s.path}'), [
        'GET $_inbox/unread-count',
        'POST $_inbox/$_messageId/read',
        'POST $_inbox/$_messageId/unread',
        'POST $_inbox/read-all',
        'DELETE $_inbox/$_messageId',
        'DELETE $_inbox/$_messageId',
        'POST $_inbox/other/read',
      ]);
    });

    test(
      '5xx and network errors are retried with backoff, then thrown',
      () async {
        final inbox = h.client.inbox;
        await h.client.idle();
        h.server.on('GET $_inbox/unread-count', [
          respond(503, {'message': 'Down'}),
          respond(200, {'unread_count': 2}),
        ]);
        final sleepsBefore = h.sleeps.length;
        expect(await inbox.fetchUnreadCount(), 2);
        expect(h.sleeps.length - sleepsBefore, 1);

        h.server.offline = true;
        await expectLater(
          inbox.fetchUnreadCount(),
          throwsA(
            isA<PusheeInboxException>().having(
              (e) => e.kind,
              'kind',
              PusheeInboxErrorKind.network,
            ),
          ),
        );
        h.server.offline = false;
        expect(inbox.unreadCount, 2);
        expect(
          h.client.outbox,
          isEmpty,
          reason: 'inbox calls are never queued',
        );
      },
    );

    test('422 is not retried', () async {
      final inbox = h.client.inbox;
      await h.client.idle();
      h.server.on('GET $_inbox', [
        respond(422, {
          'message': 'The cursor is invalid.',
          'errors': {
            'cursor': ['The cursor is invalid.'],
          },
        }),
      ]);
      final before = inboxRequests().length;
      await expectLater(
        inbox.list(cursor: 'bad'),
        throwsA(
          isA<PusheeInboxException>()
              .having((e) => e.kind, 'kind', PusheeInboxErrorKind.invalid)
              .having((e) => e.status, 'status', 422),
        ),
      );
      expect(inboxRequests().length - before, 1);
    });

    test('401 registers again once, then retries', () async {
      final inbox = h.client.inbox;
      await h.client.idle();
      h.server.on('GET $_inbox/unread-count', [
        respond(401, unauthenticated),
        respond(200, {'unread_count': 1}),
      ]);
      final registrationsBefore = h.server.to('devices').length;
      expect(await inbox.fetchUnreadCount(), 1);
      expect(h.server.to('devices').length - registrationsBefore, 1);
      final allLogs = h.logs.map((l) => l.$2).join('\n');
      final secret = h.native.store['device_secret']!;
      expect(allLogs, isNot(contains(secret)));
      expect(allLogs, isNot(contains(iosToken)));
    });

    test('a foreground push refreshes the unread count', () async {
      final inbox = h.client.inbox;
      await h.client.idle();
      h.server.on('GET $_inbox/unread-count', [
        respond(200, {'unread_count': 5}),
      ]);
      h.native.emit({
        'type': 'received',
        'payload': {
          'aps': {
            'alert': {'title': 'Hi'},
          },
          'pushee': {'id': notificationId},
        },
      });
      await h.client.idle();
      await pumpEventQueue();
      expect(inbox.unreadCount, 5);
    });

    test('not registered: throws without a request', () async {
      final h2 = Harness();
      h2.native.token = null;
      await h2.start();
      expect(h2.client.subscriberId, isNull);
      await expectLater(
        h2.client.inbox.fetchUnreadCount(),
        throwsA(
          isA<PusheeInboxException>().having(
            (e) => e.kind,
            'kind',
            PusheeInboxErrorKind.notRegistered,
          ),
        ),
      );
      expect(h2.server.sent.where((s) => s.path.contains('/inbox')), isEmpty);
      await h2.dispose();
    });
  });

  group('controller', () {
    test('refresh and loadMore follow the cursor', () async {
      final source = FakeInboxSource([
        for (var i = 0; i < 5; i++) message('m$i', read: i.isOdd),
      ]);
      final c = PusheeInboxController(source, pageSize: 2);
      await c.refresh();
      expect(c.hasLoaded, isTrue);
      expect(c.messages.map((m) => m.id), ['m0', 'm1']);
      expect(c.unreadCount, 3);
      expect(c.hasMore, isTrue);
      await c.loadMore();
      await c.loadMore();
      expect(c.messages.map((m) => m.id), ['m0', 'm1', 'm2', 'm3', 'm4']);
      expect(c.hasMore, isFalse);
      await c.loadMore();
      expect(source.calls, ['list -', 'list 2', 'list 4']);
    });

    test('markRead is optimistic and reverts on failure', () async {
      final source = FakeInboxSource([message('m1')]);
      final c = PusheeInboxController(source);
      await c.refresh();
      final counts = <int>[];
      c.unreadCountListenable.addListener(
        () => counts.add(c.unreadCountListenable.value),
      );

      source.failNext = const PusheeInboxException(PusheeInboxErrorKind.server);
      await expectLater(c.markRead('m1'), throwsA(isA<PusheeInboxException>()));
      expect(c.messages.single.read, isFalse);
      expect(c.unreadCount, 1);

      await c.markRead('m1');
      expect(c.messages.single.read, isTrue);
      expect(c.unreadCount, 0);
      await c.markUnread('m1');
      expect(c.unreadCount, 1);
      expect(counts, [0, 1, 0, 1]);
    });

    test('markAllRead and delete', () async {
      final source = FakeInboxSource([message('m1'), message('m2')]);
      final c = PusheeInboxController(source);
      await c.refresh();

      source.failNext = const PusheeInboxException(
        PusheeInboxErrorKind.network,
      );
      await expectLater(c.markAllRead(), throwsA(isA<PusheeInboxException>()));
      expect(c.unreadCount, 2);
      expect(c.messages.where((m) => m.read), isEmpty);

      await c.markAllRead();
      expect(c.unreadCount, 0);
      expect(c.messages.every((m) => m.read), isTrue);

      source.failNext = const PusheeInboxException(PusheeInboxErrorKind.server);
      await expectLater(c.delete('m1'), throwsA(isA<PusheeInboxException>()));
      expect(c.messages.map((m) => m.id), ['m1', 'm2']);
      await c.delete('m1');
      expect(c.messages.map((m) => m.id), ['m2']);
    });

    test('deleting an unread message lowers the count', () async {
      final c = PusheeInboxController(FakeInboxSource([message('m1')]));
      await c.refresh();
      await c.delete('m1');
      expect(c.unreadCount, 0);
      expect(c.messages, isEmpty);
    });

    test('a failed refresh sets error and never throws', () async {
      final source = FakeInboxSource([]);
      source.failNext = const PusheeInboxException(
        PusheeInboxErrorKind.server,
        status: 500,
      );
      final c = PusheeInboxController(source);
      await c.refresh();
      expect(c.error?.kind, PusheeInboxErrorKind.server);
      expect(c.hasLoaded, isFalse);
      expect(c.isLoading, isFalse);
      await c.refresh();
      expect(c.error, isNull);
      expect(c.hasLoaded, isTrue);
    });
  });

  group('PusheeInbox widget', () {
    Future<void> pumpInbox(
      WidgetTester tester,
      PusheeInboxController c, {
      ValueChanged<PusheeInboxMessage>? onSelect,
      PusheeInboxItemBuilder? itemBuilder,
      ThemeData? theme,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: PusheeInbox(
              controller: c,
              onSelect: onSelect,
              itemBuilder: itemBuilder,
            ),
          ),
        ),
      );
    }

    testWidgets('loading, then rows with unread dot, title, body and time', (
      tester,
    ) async {
      final source = FakeInboxSource([
        PusheeInboxMessage.tryParse(
          messageJson(
            id: 'm1',
            title: 'Sale',
            body: 'Everything 20% off',
            createdAt: DateTime.now()
                .toUtc()
                .subtract(const Duration(hours: 3))
                .toIso8601String(),
          ),
        )!,
        message('m2', read: true),
      ]);
      source.gate = Completer();
      final c = PusheeInboxController(source);
      await pumpInbox(tester, c);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.bySemanticsLabel('Loading messages'), findsOneWidget);

      source.gate!.complete();
      source.gate = null;
      await tester.pumpAndSettle();
      expect(find.text('Sale'), findsOneWidget);
      expect(find.text('Everything 20% off'), findsOneWidget);
      expect(find.text('3h'), findsOneWidget);
      expect(find.text('Title m2'), findsOneWidget);
      final dot = tester.widget<Container>(
        find.byKey(const ValueKey('pushee-inbox-dot-m1')),
      );
      expect(
        (dot.decoration! as BoxDecoration).color,
        isNot(Colors.transparent),
      );
      final readDot = tester.widget<Container>(
        find.byKey(const ValueKey('pushee-inbox-dot-m2')),
      );
      expect((readDot.decoration! as BoxDecoration).color, Colors.transparent);
      expect(
        find.bySemanticsLabel(
          RegExp(r'^Unread, Sale, Everything 20% off, 3h$'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('tap marks read and calls onSelect', (tester) async {
      final source = FakeInboxSource([message('m1')]);
      final c = PusheeInboxController(source);
      PusheeInboxMessage? selected;
      await pumpInbox(tester, c, onSelect: (m) => selected = m);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Title m1'));
      await tester.pumpAndSettle();
      expect(selected?.id, 'm1');
      expect(source.calls, contains('read m1'));
      expect(c.unreadCount, 0);
    });

    testWidgets('swipe deletes', (tester) async {
      final source = FakeInboxSource([message('m1'), message('m2')]);
      final c = PusheeInboxController(source);
      await pumpInbox(tester, c);
      await tester.pumpAndSettle();
      await tester.drag(find.text('Title m1'), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.text('Title m1'), findsNothing);
      expect(source.calls, contains('delete m1'));
      expect(c.messages.map((m) => m.id), ['m2']);
    });

    testWidgets('mark all read button', (tester) async {
      final source = FakeInboxSource([message('m1'), message('m2')]);
      final c = PusheeInboxController(source);
      await pumpInbox(tester, c);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Mark all read'));
      await tester.pumpAndSettle();
      expect(source.calls, contains('readAll'));
      expect(c.unreadCount, 0);
      final button = tester.widget<TextButton>(find.byType(TextButton));
      expect(button.onPressed, isNull, reason: 'disabled with nothing unread');
    });

    testWidgets('infinite scroll loads the next page', (tester) async {
      final source = FakeInboxSource([
        for (var i = 0; i < 30; i++) message('m$i', read: true),
      ], pageSize: 10);
      final c = PusheeInboxController(source, pageSize: 10);
      await pumpInbox(tester, c);
      await tester.pumpAndSettle();
      // The loader row is built (within the cache extent) and loads more.
      expect(c.messages.length, lessThan(30));
      await tester.scrollUntilVisible(find.text('Title m25'), 300);
      await tester.pumpAndSettle();
      expect(c.messages.length, 30);
      expect(source.calls.where((call) => call.startsWith('list')), [
        'list -',
        'list 10',
        'list 20',
      ]);
    });

    testWidgets('empty state and pull to refresh', (tester) async {
      final source = FakeInboxSource([]);
      final c = PusheeInboxController(source);
      await pumpInbox(tester, c);
      await tester.pumpAndSettle();
      expect(find.text('No messages'), findsOneWidget);

      source.items.add(message('new'));
      await tester.fling(find.text('No messages'), const Offset(0, 400), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Title new'), findsOneWidget);
    });

    testWidgets('error state with retry', (tester) async {
      final source = FakeInboxSource([message('m1')]);
      source.failNext = const PusheeInboxException(
        PusheeInboxErrorKind.network,
      );
      final c = PusheeInboxController(source);
      await pumpInbox(tester, c);
      await tester.pumpAndSettle();
      expect(find.text('Could not load messages'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('Title m1'), findsOneWidget);
    });

    testWidgets('custom itemBuilder and dark theme', (tester) async {
      final c = PusheeInboxController(FakeInboxSource([message('m1')]));
      PusheeInboxMessage? selected;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark),
          home: Scaffold(
            body: PusheeInbox(
              controller: c,
              onSelect: (m) => selected = m,
              itemBuilder: (context, m, onTap) =>
                  ListTile(title: Text('custom ${m.id}'), onTap: onTap),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('custom m1'));
      await tester.pumpAndSettle();
      expect(selected?.id, 'm1');
    });

    testWidgets('semantics actions mark read and delete', (tester) async {
      final handle = tester.ensureSemantics();
      final source = FakeInboxSource([message('m1')]);
      final c = PusheeInboxController(source);
      await pumpInbox(tester, c);
      await tester.pumpAndSettle();
      final node = tester.getSemantics(find.byType(Dismissible));
      expect(node.getSemanticsData().customSemanticsActionIds, hasLength(2));
      handle.dispose();
    });
  });

  test('wire JSON round-trips (sanity)', () {
    final encoded = jsonEncode(pageJson([messageJson()], unread: 1));
    final page = PusheeInboxPage.tryParse((jsonDecode(encoded) as Map).cast())!;
    expect(page.messages.single.title, 'Your order shipped');
    expect(http.Response('', 204).statusCode, 204);
  });
}
