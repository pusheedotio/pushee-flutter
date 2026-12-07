import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pushee/pushee.dart';
import 'package:pushee/src/client.dart';
import 'package:pushee/src/logger.dart';
import 'package:pushee/src/platform.dart';

const iosToken =
    'a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90';
const rotatedIosToken =
    '0f9e8d7c6b5a49382716f5e4d3c2b1a00f9e8d7c6b5a49382716f5e4d3c2b1a0';
const androidToken = 'fcm-token-example:APA91bH-example_registration.token';
const appKey = 'pk_test_0123456789abcdef';
const subscriberId = '01jc5x3k9m2v7n4q8r6t0y1zsub';
const notificationId = '01jc5x3k9m2v7n4q8r6t0y1zab';
const testVectorHash =
    '86a7fc2883ace458e6fe1fb45d4672e7a35adc38383b0e1b0870cd6a42d1ddd8';

/// The native layer, faked at the method channel / event channel boundary.
class FakeNative {
  FakeNative({
    this.platform = 'ios',
    String? token,
    this.appIdentifier = 'com.acme.app',
  }) : token = token ?? (platform == 'ios' ? iosToken : androidToken);

  final String platform;
  final String appIdentifier;
  String? token;
  String? rotatedToken;
  bool notificationsEnabled = true;
  bool permissionResult = true;
  bool failWrites = false;
  String apnsEnvironment = 'sandbox';
  final Map<String, String> store = {};
  final List<String> openedUrls = [];
  bool openUrlResult = true;
  final List<MethodCall> calls = [];
  final List<Map<Object?, Object?>> _pending = [];
  MockStreamHandlerEventSink? _sink;

  TestDefaultBinaryMessenger get _messenger =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  void install() {
    _messenger.setMockMethodCallHandler(MethodChannelPushee.methodChannel, (
      call,
    ) async {
      calls.add(call);
      final args = (call.arguments as Map?)?.cast<String, Object?>();
      switch (call.method) {
        case 'initialize':
          return {
            'platform': platform,
            'appIdentifier': appIdentifier,
            if (platform == 'ios') 'apnsEnvironment': apnsEnvironment,
            'timezone': 'Europe/Berlin',
            'language': 'de-DE',
            'country': 'DE',
            'notificationsEnabled': notificationsEnabled,
          };
        case 'getToken':
          return token;
        case 'rotateToken':
          if (platform != 'android') return null;
          token = rotatedToken;
          return rotatedToken;
        case 'requestPermission':
          notificationsEnabled = permissionResult;
          return permissionResult;
        case 'notificationsEnabled':
          return notificationsEnabled;
        case 'secureWrite':
          if (failWrites) return false;
          store[args!['key'] as String] = args['value'] as String;
          return true;
        case 'secureRead':
          return store[args!['key'] as String];
        case 'secureDelete':
          store.remove(args!['key'] as String);
          return null;
        case 'setupDefaultLiveActivities':
          if (platform != 'ios') {
            throw PlatformException(
              code: 'unsupported_platform',
              message: 'Live Activities are only available on iOS',
            );
          }
          return null;
        case 'openUrl':
          openedUrls.add(args!['url'] as String);
          return openUrlResult;
        case 'setBadgeCount':
          return null;
      }
      throw MissingPluginException(call.method);
    });
    _messenger.setMockStreamHandler(
      MethodChannelPushee.eventChannel,
      MockStreamHandler.inline(
        onListen: (arguments, events) {
          _sink = events;
          for (final event in _pending) {
            events.success(event);
          }
          _pending.clear();
        },
        onCancel: (_) => _sink = null,
      ),
    );
  }

  void uninstall() {
    _messenger.setMockMethodCallHandler(
      MethodChannelPushee.methodChannel,
      null,
    );
    _messenger.setMockStreamHandler(MethodChannelPushee.eventChannel, null);
    _sink = null;
  }

  /// Sends an event from "native"; buffered until Dart listens, like the real
  /// plugins do.
  void emit(Map<Object?, Object?> event) {
    final sink = _sink;
    if (sink == null) {
      _pending.add(event);
    } else {
      sink.success(event);
    }
  }

  List<String> get methodNames => calls.map((c) => c.method).toList();

  /// Calls Dart from "native" on the method channel, like the plugins do
  /// for `shouldPresent`. Returns the decoded answer; null when Dart has no
  /// handler (the native side treats that as notImplemented).
  Future<Object?> callDart(String method, Object? arguments) async {
    const codec = StandardMethodCodec();
    final reply = Completer<ByteData?>();
    await _messenger.handlePlatformMessage(
      MethodChannelPushee.methodChannel.name,
      codec.encodeMethodCall(MethodCall(method, arguments)),
      reply.complete,
    );
    final data = await reply.future;
    return data == null ? null : codec.decodeEnvelope(data);
  }
}

/// A recorded HTTP request.
class Sent {
  Sent(this.request)
    : body = request.body.isEmpty ? null : jsonDecode(request.body);

  final http.Request request;
  final Object? body;

  String get method => request.method;
  String get path => request.url.path;
  Map<String, String> get headers => request.headers;
  Map<String, Object?> get json => (body as Map).cast<String, Object?>();
}

typedef Responder = http.Response Function(Sent sent);

/// The Pushee API, faked with package:http's MockClient. Each route answers
/// from a queue of responses (the last one repeats) or a default.
class FakeServer {
  final List<Sent> sent = [];
  final Map<String, List<Responder>> _routes = {};
  bool offline = false;

  late final MockClient client = MockClient((request) async {
    final s = Sent(request);
    sent.add(s);
    if (offline) throw http.ClientException('offline');
    final key = '${request.method} ${_routeOf(request.url.path)}';
    final queue = _routes[key];
    if (queue != null && queue.isNotEmpty) {
      final responder = queue.length > 1 ? queue.removeAt(0) : queue.first;
      return responder(s);
    }
    return _default(s, key);
  });

  static String _routeOf(String path) {
    if (path.contains('/live-activities/')) return 'live-activities';
    if (path.endsWith('/push-to-start')) return 'push-to-start';
    if (path.endsWith('/identity')) return 'identity';
    if (path.endsWith('/tags')) return 'tags';
    // Before the generic `/events`: in-app events also end in /events.
    if (path.contains('/in-app-messages/') && path.endsWith('/events')) {
      return 'iam-events';
    }
    if (path.endsWith('/in-app-messages')) return 'in-app-messages';
    if (path.contains('/devices/') && path.endsWith('/events')) {
      return 'customEvents';
    }
    if (path.endsWith('/events')) return 'events';
    if (path.endsWith('/devices')) return 'devices';
    if (path.endsWith('/ping')) return 'ping';
    return path;
  }

  /// Queues responses for `METHOD route` (route: devices, identity, tags,
  /// events, customEvents, in-app-messages, iam-events, ping).
  void on(String route, List<Responder> responders) =>
      _routes[route] = [...responders];

  http.Response _default(Sent s, String key) {
    switch (key) {
      case 'POST devices':
        return json(201, registered());
      case 'PUT identity':
        final externalId = s.json['external_id'];
        return json(200, {
          'id': subscriberId,
          'external_id': externalId,
          'identity_verified':
              externalId != null && s.json['identity_hash'] != null,
        });
      case 'PUT tags':
        return json(200, {'tags': s.json['tags']});
      case 'POST events':
      case 'POST iam-events':
        return http.Response('', 204);
      case 'POST customEvents':
        return json(200, {'accepted': (s.json['events'] as List).length});
      case 'GET in-app-messages':
        return json(200, {'messages': []}, headers: {'etag': '"empty"'});
      case 'POST ping':
        return json(200, {'project': 'prj_1'});
      case 'PUT live-activities':
      case 'PUT push-to-start':
        return json(201, {'status': 'active'});
      case 'DELETE live-activities':
      case 'DELETE push-to-start':
        return http.Response('', 204);
    }
    return json(404, {'message': 'Not found.'});
  }

  List<Sent> to(String route) =>
      sent.where((s) => _routeOf(s.path) == route).toList();
}

Map<String, Object?> registered({
  bool required = false,
  bool verified = false,
}) => {
  'id': subscriberId,
  'identity': {'required': required, 'verified': verified},
};

http.Response json(
  int status,
  Object body, {
  Map<String, String> headers = const {},
}) => http.Response(
  jsonEncode(body),
  status,
  headers: {'content-type': 'application/json', ...headers},
);

Responder respond(
  int status,
  Object body, {
  Map<String, String> headers = const {},
}) =>
    (_) => json(status, body, headers: headers);

Responder respondEmpty(int status, {Map<String, String> headers = const {}}) =>
    (_) => http.Response('', status, headers: headers);

const unauthenticated = {'message': 'Unauthenticated.'};
const subscriberLimit = {
  'message': 'Subscriber limit reached for this plan.',
  'code': 'subscriber_limit_reached',
};

/// Everything a client under test needs.
class Harness {
  Harness({
    String platform = 'ios',
    this.identityHashProvider,
    this.consentRequired = false,
    this.presentationTimeout = const Duration(milliseconds: 2500),
    this.openLaunchUrl = true,
  }) : native = FakeNative(platform: platform);

  final bool consentRequired;
  final bool openLaunchUrl;
  final Duration presentationTimeout;

  final FakeNative native;
  final FakeServer server = FakeServer();
  final List<Duration> sleeps = [];
  final List<(PusheeLogLevel, String)> logs = [];
  final PusheeIdentityHashProvider? identityHashProvider;
  DateTime now = DateTime.utc(2026, 11, 2, 12);
  PusheeEventBus bus = PusheeEventBus();
  PusheeClient? _client;

  PusheeClient get client => _client!;

  PusheeClient build() {
    native.install();
    _client = PusheeClient(
      appKey: appKey,
      platform: MethodChannelPushee(),
      httpClient: server.client,
      logger: PusheeLogger(
        level: PusheeLogLevel.debug,
        handler: (level, message) => logs.add((level, message)),
      ),
      events: bus,
      identityHashProvider: identityHashProvider,
      clock: () => now,
      sleep: (d) async => sleeps.add(d),
      random: Random(42),
      consentRequired: consentRequired,
      presentationTimeout: presentationTimeout,
      openLaunchUrl: openLaunchUrl,
    );
    return _client!;
  }

  Future<PusheeClient> start() async {
    final c = build();
    await c.start();
    await c.idle();
    return c;
  }

  /// A second app launch with the same storage.
  Future<PusheeClient> relaunch() async {
    await _client?.dispose();
    native.uninstall();
    bus = PusheeEventBus();
    return start();
  }

  Future<void> dispose() async {
    await _client?.dispose();
    native.uninstall();
  }

  List<String> errorLogs() =>
      logs.where((l) => l.$1 == PusheeLogLevel.error).map((l) => l.$2).toList();
}
