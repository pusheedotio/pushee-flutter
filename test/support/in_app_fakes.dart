import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pushee/src/api.dart';
import 'package:pushee/src/in_app/controller.dart';
import 'package:pushee/src/logger.dart';
import 'package:pushee/src/models.dart';

/// A message in wire form.
Map<String, Object?> wireMessage(
  String id, {
  List<Map<String, Object?>> triggers = const [
    {'type': 'session_start'},
  ],
  Map<String, Object?> frequency = const {'type': 'every_session'},
  int priority = 0,
  String layout = 'modal',
  List<Map<String, Object?>> buttons = const [],
  Object? dismissAfterSeconds,
  Map<String, Object?> state = const {'shown_count': 0, 'last_shown_at': null},
  String? endsAt,
}) =>
    {
      'id': id,
      'priority': priority,
      'triggers': triggers,
      'frequency': {'hours': null, 'max_times': null, ...frequency},
      'starts_at': null,
      'ends_at': endsAt,
      'content': {
        'layout': layout,
        'title': 'Title $id',
        'body': 'Body $id',
        'image_url': null,
        'colors': null,
        'dark_colors': null,
        'buttons': buttons,
        'close_button': true,
        'dismiss_after_seconds': dismissAfterSeconds,
      },
      'state': state,
    };

ApiResponse ok(List<Map<String, Object?>> messages, {String etag = '"v1"'}) =>
    PusheeApi.classify(http.Response(jsonEncode({'messages': messages}), 200,
        headers: {'etag': etag}));

ApiResponse status(int code, {Map<String, String> headers = const {}}) =>
    PusheeApi.classify(http.Response('', code, headers: headers));

/// Timers driven by [advance], with a clock that moves with them.
class FakeTime {
  DateTime now = DateTime.utc(2026, 11, 2, 12);
  final List<_FakeTimer> _timers = [];

  DateTime clock() => now;

  Timer timer(Duration delay, void Function() callback) {
    final t = _FakeTimer(now.add(delay), callback);
    _timers.add(t);
    return t;
  }

  int get pending => _timers.where((t) => t.isActive).length;

  /// Moves the clock, firing due timers in order.
  Future<void> advance(Duration by) async {
    final end = now.add(by);
    while (true) {
      final due = _timers.where((t) => t.isActive && !t.due.isAfter(end)).toList()
        ..sort((a, b) => a.due.compareTo(b.due));
      if (due.isEmpty) break;
      final next = due.first;
      now = next.due;
      next.fire();
      await pumpMicrotasks();
    }
    now = end;
    await pumpMicrotasks();
  }
}

Future<void> pumpMicrotasks() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _FakeTimer implements Timer {
  _FakeTimer(this.due, this._callback);

  final DateTime due;
  final void Function() _callback;
  bool _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

class FakeBackend implements InAppBackend {
  @override
  final PusheeLogger log = PusheeLogger(level: PusheeLogLevel.none);

  @override
  bool allowed = true;

  @override
  String? subscriberId = 'sub_1';

  /// Answers to fetches in order; the last one repeats. Empty: offline.
  List<ApiResponse?> responses = [];
  final List<String?> fetchedWithEtag = [];
  final List<(String, String, String?)> reports = [];
  final Map<String, String> store = {};
  final List<Uri> opened = [];
  bool openResult = true;
  int permissionRequests = 0;
  final Map<String, Object> tags = {};

  @override
  Future<ApiResponse?> fetch({String? etag}) async {
    fetchedWithEtag.add(etag);
    if (responses.isEmpty) return const ApiResponse(ApiOutcome.network);
    return responses.length > 1 ? responses.removeAt(0) : responses.first;
  }

  @override
  Future<void> report(String messageId, String type, {String? buttonId}) async =>
      reports.add((messageId, type, buttonId));

  @override
  Future<String?> read(String key) async => store[key];

  @override
  Future<void> write(String key, String value) async => store[key] = value;

  @override
  Future<bool> openUrl(Uri url) async {
    opened.add(url);
    return openResult;
  }

  @override
  Future<void> requestPushPermission() async => permissionRequests++;

  @override
  Future<void> setTag(String key, Object value) async => tags[key] = value;
}
