import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// How the SDK must treat an answer (docs/sdk-contract.md, retry rules).
enum ApiOutcome {
  /// 2xx.
  success,

  /// 304: the cached copy is still current (`If-None-Match`).
  notModified,

  /// Network error or timeout: retry with backoff.
  network,

  /// 5xx: retry with backoff.
  server,

  /// 429: wait at least Retry-After, then retry with backoff.
  rateLimited,

  /// 401: do not retry unchanged.
  unauthenticated,

  /// 402 `subscriber_limit_reached`: back off for at least an hour.
  subscriberLimitReached,

  /// 404: the app is not configured in the project. Do not retry.
  notFound,

  /// 422: validation. Do not retry.
  invalid,

  /// Any other 4xx (including 413 from the proxy). Do not retry.
  clientError,
}

class ApiResponse {
  const ApiResponse(this.outcome,
      {this.status, this.json, this.retryAfter, this.etag});

  final ApiOutcome outcome;
  final int? status;
  final Map<String, Object?>? json;
  final Duration? retryAfter;

  /// The `ETag` header, when the server sent one.
  final String? etag;

  bool get isRetryable =>
      outcome == ApiOutcome.network ||
      outcome == ApiOutcome.server ||
      outcome == ApiOutcome.rateLimited;

  /// The validation error fields of a 422.
  Set<String> get errorFields {
    final errors = json?['errors'];
    return errors is Map ? errors.keys.whereType<String>().toSet() : const {};
  }

  /// A description safe for logs (never contains request data).
  String describe() {
    final message = json?['message'];
    final code = json?['code'];
    return [
      if (status != null) 'HTTP $status' else outcome.name,
      if (code is String) 'code=$code',
      if (message is String && outcome != ApiOutcome.success) '"$message"',
    ].join(' ');
  }
}

/// Builds the SDK HTTP requests exactly as docs/sdk-contract.md describes
/// them and classifies the answers. It never retries by itself.
class PusheeApi {
  PusheeApi({
    required this.appKey,
    required http.Client client,
    this.timeout = const Duration(seconds: 20),
  }) : _client = client;

  static const appKeyHeader = 'X-Pushee-App-Key';
  static const deviceSecretHeader = 'X-Pushee-Device-Secret';

  static final _base = Uri.parse('https://pushee.io');

  final String appKey;
  final http.Client _client;
  final Duration timeout;

  Uri url(String path) => _base.replace(path: '/api/v1/sdk/$path');

  Map<String, String> _headers({String? deviceSecret}) => {
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        appKeyHeader: appKey,
        deviceSecretHeader: ?deviceSecret,
      };

  /// `POST /api/v1/sdk/devices`. The secret travels in the body.
  Future<ApiResponse> register(Map<String, Object?> body) =>
      _send('POST', url('devices'), _headers(), body);

  /// `PUT /api/v1/sdk/devices/{id}/identity`. `external_id` is always sent.
  Future<ApiResponse> identify({
    required String subscriberId,
    required String deviceSecret,
    required String? externalId,
    String? identityHash,
  }) =>
      _send(
        'PUT',
        url('devices/${Uri.encodeComponent(subscriberId)}/identity'),
        _headers(deviceSecret: deviceSecret),
        {
          'external_id': externalId,
          if (externalId != null && identityHash != null)
            'identity_hash': identityHash,
        },
      );

  /// `PUT /api/v1/sdk/devices/{id}/tags` (merges; null removes).
  Future<ApiResponse> tags({
    required String subscriberId,
    required String deviceSecret,
    required Map<String, Object?> tags,
  }) =>
      _send(
        'PUT',
        url('devices/${Uri.encodeComponent(subscriberId)}/tags'),
        _headers(deviceSecret: deviceSecret),
        {'tags': tags},
      );

  /// `PUT /api/v1/sdk/devices/{id}/live-activities/{activity_id}`: registers
  /// or replaces the update token of a running Live Activity.
  Future<ApiResponse> enterLiveActivity({
    required String subscriberId,
    required String deviceSecret,
    required String activityId,
    required String activityType,
    required String token,
  }) =>
      _send(
        'PUT',
        _liveActivityUrl(subscriberId, activityId),
        _headers(deviceSecret: deviceSecret),
        {'activity_type': activityType, 'token': token},
      );

  /// `DELETE /api/v1/sdk/devices/{id}/live-activities/{activity_id}`. 204,
  /// also for an unknown activity.
  Future<ApiResponse> exitLiveActivity({
    required String subscriberId,
    required String deviceSecret,
    required String activityId,
  }) =>
      _send(
        'DELETE',
        _liveActivityUrl(subscriberId, activityId),
        _headers(deviceSecret: deviceSecret),
        null,
      );

  /// `PUT /api/v1/sdk/devices/{id}/live-activity-types/{type}/push-to-start`
  /// (iOS 17.2+).
  Future<ApiResponse> setPushToStartToken({
    required String subscriberId,
    required String deviceSecret,
    required String activityType,
    required String token,
  }) =>
      _send(
        'PUT',
        _pushToStartUrl(subscriberId, activityType),
        _headers(deviceSecret: deviceSecret),
        {'token': token},
      );

  /// `DELETE /api/v1/sdk/devices/{id}/live-activity-types/{type}/push-to-start`.
  Future<ApiResponse> removePushToStartToken({
    required String subscriberId,
    required String deviceSecret,
    required String activityType,
  }) =>
      _send(
        'DELETE',
        _pushToStartUrl(subscriberId, activityType),
        _headers(deviceSecret: deviceSecret),
        null,
      );

  Uri _liveActivityUrl(String subscriberId, String activityId) =>
      url('devices/${Uri.encodeComponent(subscriberId)}/live-activities/'
          '${Uri.encodeComponent(activityId)}');

  Uri _pushToStartUrl(String subscriberId, String activityType) =>
      url('devices/${Uri.encodeComponent(subscriberId)}/live-activity-types/'
          '${Uri.encodeComponent(activityType)}/push-to-start');

  /// `POST /api/v1/sdk/events`. The subscriber id is in the body.
  Future<ApiResponse> event({
    required String subscriberId,
    required String deviceSecret,
    required String notificationId,
    required String type,
    String? action,
  }) =>
      _send(
        'POST',
        url('events'),
        _headers(deviceSecret: deviceSecret),
        {
          'subscriber': subscriberId,
          'notification': notificationId,
          'type': type,
          'action': ?action,
        },
      );

  /// `POST /api/v1/sdk/devices/{id}/events`: 1 to 50 custom events.
  Future<ApiResponse> customEvents({
    required String subscriberId,
    required String deviceSecret,
    required List<Map<String, Object?>> events,
  }) =>
      _send(
        'POST',
        url('devices/${Uri.encodeComponent(subscriberId)}/events'),
        _headers(deviceSecret: deviceSecret),
        {'events': events},
      );

  /// `GET /api/v1/sdk/devices/{id}/in-app-messages`, conditional on [etag]
  /// (`If-None-Match`): a 304 means the cached list is still current.
  Future<ApiResponse> inAppMessages({
    required String subscriberId,
    required String deviceSecret,
    String? language,
    String? etag,
  }) {
    final base =
        url('devices/${Uri.encodeComponent(subscriberId)}/in-app-messages');
    final uri = language == null || language.isEmpty
        ? base
        : base.replace(queryParameters: {'language': language});
    return _send('GET', uri, {
      ..._headers(deviceSecret: deviceSecret)..remove('Content-Type'),
      'If-None-Match': ?etag,
    }, null);
  }

  /// `POST /api/v1/sdk/devices/{id}/in-app-messages/{message}/events`.
  Future<ApiResponse> inAppEvent({
    required String subscriberId,
    required String deviceSecret,
    required String messageId,
    required String type,
    String? buttonId,
  }) =>
      _send(
        'POST',
        url('devices/${Uri.encodeComponent(subscriberId)}/in-app-messages/'
            '${Uri.encodeComponent(messageId)}/events'),
        _headers(deviceSecret: deviceSecret),
        {'type': type, 'button_id': ?buttonId},
      );

  Uri _inbox(String subscriberId, [String suffix = '']) =>
      url('devices/${Uri.encodeComponent(subscriberId)}/inbox$suffix');

  /// `GET /api/v1/sdk/devices/{id}/inbox?limit=&cursor=&unread=1`.
  Future<ApiResponse> inboxList({
    required String subscriberId,
    required String deviceSecret,
    int? limit,
    String? cursor,
    bool unreadOnly = false,
  }) {
    final query = {
      if (limit != null) 'limit': '$limit',
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      if (unreadOnly) 'unread': '1',
    };
    final uri = _inbox(subscriberId);
    return _send('GET', query.isEmpty ? uri : uri.replace(queryParameters: query),
        _headers(deviceSecret: deviceSecret), null);
  }

  /// `GET /api/v1/sdk/devices/{id}/inbox/unread-count`.
  Future<ApiResponse> inboxUnreadCount({
    required String subscriberId,
    required String deviceSecret,
  }) =>
      _send('GET', _inbox(subscriberId, '/unread-count'),
          _headers(deviceSecret: deviceSecret), null);

  /// `POST /api/v1/sdk/devices/{id}/inbox/{message}/read` (or `/unread`).
  Future<ApiResponse> inboxSetRead({
    required String subscriberId,
    required String deviceSecret,
    required String messageId,
    required bool read,
  }) =>
      _send(
          'POST',
          _inbox(subscriberId,
              '/${Uri.encodeComponent(messageId)}/${read ? 'read' : 'unread'}'),
          _headers(deviceSecret: deviceSecret),
          null);

  /// `POST /api/v1/sdk/devices/{id}/inbox/read-all`.
  Future<ApiResponse> inboxMarkAllRead({
    required String subscriberId,
    required String deviceSecret,
  }) =>
      _send('POST', _inbox(subscriberId, '/read-all'),
          _headers(deviceSecret: deviceSecret), null);

  /// `DELETE /api/v1/sdk/devices/{id}/inbox/{message}`.
  Future<ApiResponse> inboxDelete({
    required String subscriberId,
    required String deviceSecret,
    required String messageId,
  }) =>
      _send('DELETE', _inbox(subscriberId, '/${Uri.encodeComponent(messageId)}'),
          _headers(deviceSecret: deviceSecret), null);

  /// `POST /api/v1/sdk/ping`. No body.
  Future<ApiResponse> ping() => _send('POST', url('ping'), _headers(), null);

  Future<ApiResponse> _send(
    String method,
    Uri uri,
    Map<String, String> headers,
    Map<String, Object?>? body,
  ) async {
    final http.Response response;
    try {
      final request = http.Request(method, uri)..headers.addAll(headers);
      if (body != null) request.body = jsonEncode(body);
      final streamed = await _client.send(request).timeout(timeout);
      response = await http.Response.fromStream(streamed).timeout(timeout);
    } on TimeoutException {
      return const ApiResponse(ApiOutcome.network);
    } on http.ClientException {
      return const ApiResponse(ApiOutcome.network);
    } catch (_) {
      // SocketException, HandshakeException and friends: all network.
      return const ApiResponse(ApiOutcome.network);
    }
    return classify(response);
  }

  static ApiResponse classify(http.Response response) {
    final status = response.statusCode;
    Map<String, Object?>? json;
    if (response.body.isNotEmpty) {
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) json = decoded.cast<String, Object?>();
      } on FormatException {
        json = null; // e.g. the proxy's HTML 413 page.
      }
    }
    final retryAfterHeader = response.headers['retry-after'];
    final retryAfterSeconds =
        retryAfterHeader == null ? null : int.tryParse(retryAfterHeader.trim());
    final retryAfter =
        retryAfterSeconds == null ? null : Duration(seconds: retryAfterSeconds);

    final ApiOutcome outcome;
    if (status >= 200 && status < 300) {
      outcome = ApiOutcome.success;
    } else if (status == 304) {
      outcome = ApiOutcome.notModified;
    } else if (status == 401) {
      outcome = ApiOutcome.unauthenticated;
    } else if (status == 402) {
      // Any 402 is treated as the plan limit: the only 402 the API sends.
      outcome = ApiOutcome.subscriberLimitReached;
    } else if (status == 404) {
      outcome = ApiOutcome.notFound;
    } else if (status == 422) {
      outcome = ApiOutcome.invalid;
    } else if (status == 429) {
      outcome = ApiOutcome.rateLimited;
    } else if (status >= 500) {
      outcome = ApiOutcome.server;
    } else {
      outcome = ApiOutcome.clientError;
    }
    final etag = response.headers['etag'];
    return ApiResponse(outcome,
        status: status,
        json: json,
        retryAfter: retryAfter,
        etag: etag == null || etag.isEmpty ? null : etag);
  }
}
