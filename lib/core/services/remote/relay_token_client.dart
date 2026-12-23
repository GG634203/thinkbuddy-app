import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import '../../models/relay_ticket.dart';
import '../logging/flutter_logger.dart';

/// Relay HTTP routes and the derived WebSocket URI.
///
/// `device_relay_base` is a *separate* service from the model gateway relay
/// (`relayBase` / `sk-…`): the two must never share a key, a resolver or a
/// variable name, or a wrong value silently produces `wss://https://…` URLs.
class RelayEndpoints {
  const RelayEndpoints._();

  static const String tokenPath = '/relay/token';
  static const String devicesPath = '/relay/devices';

  /// `POST /relay/devices/{id}/connect` — v2 免配对码一键连接。
  static const String connectSuffix = '/connect';

  /// File tunnel. The target device still comes from the bearer ticket, never
  /// a param; `d` is only the Ingress consistent-hash key (the relay hashes
  /// `/relay/http` by `$arg_d` to pick the pod holding the desktop's socket).
  static const String fileTunnelPath = '/relay/http';
  static const String phoneSocketPath = '/ws/phone';

  /// `d=` is the **desktop's** device id, never the phone's own.
  static Uri phoneSocketUri(Uri base, String desktopDeviceId) {
    final scheme = switch (base.scheme) {
      'https' => 'wss',
      'http' => 'ws',
      _ => base.scheme,
    };
    return base.replace(
      scheme: scheme,
      path: phoneSocketPath,
      queryParameters: <String, String>{'d': desktopDeviceId},
    );
  }

  static Uri tokenUri(Uri base) => base.replace(path: tokenPath);

  static Uri devicesUri(Uri base) => base.replace(path: devicesPath);

  static Uri connectUri(Uri base, String desktopDeviceId) => base.replace(
    path: '$devicesPath/${Uri.encodeComponent(desktopDeviceId)}$connectSuffix',
  );

  /// `GET /relay/http?d=<desktopDeviceId>`.
  ///
  /// `d` is **not** how the target device is chosen (the bearer ticket does
  /// that): it is the Ingress consistent-hash key and MUST be the desktop's
  /// device id — the same value as `/ws/phone?d=` — or the request lands on a
  /// pod whose ConnectionRegistry has no socket for the desktop and the relay
  /// answers 502 `device_offline`. The relay itself ignores extra query params.
  static Uri fileTunnelUri(Uri base, String desktopDeviceId) => base.replace(
    path: fileTunnelPath,
    queryParameters: <String, String>{'d': desktopDeviceId},
  );
}

/// A one-tap connection, as returned by `POST /relay/devices/{id}/connect`.
///
/// v2 replaces the 6-digit code: the relay decides from the account + the
/// desktop's `remote_enabled` switch, and echoes the desktop name so the
/// caller does not need an extra `GET /relay/devices` round-trip.
class ConnectReceipt {
  const ConnectReceipt({
    required this.deviceId,
    required this.deviceName,
    required this.phoneId,
    required this.phoneLabel,
    required this.scopes,
    required this.pairedAt,
  });

  /// The desktop's device id — the value to pass as `d=` when dialling.
  final String deviceId;

  /// Desktop display name (`relay_device.name`, may be empty).
  final String deviceName;

  final String phoneId;
  final String phoneLabel;

  /// `["remote.view","remote.answer",…]`.
  final List<String> scopes;

  /// First time this pair was created — preserved across repeat connects.
  final DateTime pairedAt;

  bool get canAnswer => scopes.contains('remote.answer');
  bool get canView => scopes.contains('remote.view');
}

/// A non-2xx answer from the relay's HTTP surface.
///
/// [code] is the relay's own error code when it sent one
/// (`auth_failed`, `invalid_platform_token`, …), otherwise the status text.
class RelayHttpException implements Exception {
  const RelayHttpException({
    required this.statusCode,
    required this.code,
    required this.message,
    this.retryAfter,
  });

  final int statusCode;
  final String code;
  final String message;

  /// Parsed `Retry-After` response header, if the relay sent one (seconds).
  final Duration? retryAfter;

  /// 401/403 mean the request's credential claim was not accepted — the case
  /// the client cannot fix by waiting. That covers a dead platform token as
  /// well as a ticket presented for the wrong device/role/phone
  /// (`device_mismatch`, `role_mismatch`, `phone_mismatch`), which all fall
  /// back to a fresh `grant_type=platform` exchange.
  bool get isCredentialRejection => statusCode == 401 || statusCode == 403;

  @override
  String toString() => 'RelayHttpException($statusCode, $code, $message)';
}

/// Exchanges platform credentials for relay tickets and verifies pairing codes.
///
/// Two invariants from the contract:
/// * request and response bodies are **snake_case** (`access_token`,
///   `expires_in`, …) — never parse them as camelCase;
/// * `refresh` rotates the ticket and must therefore be single-flight: two
///   concurrent refreshes of the same family are treated as token theft.
class RelayTokenClient {
  RelayTokenClient({
    required Uri baseUri,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 10),
    Future<void> Function(Duration) delay = Future<void>.delayed,
    double Function()? rand,
  }) : _baseUri = baseUri,
       _client = httpClient ?? http.Client(),
       _delay = delay,
       _rand = rand ?? math.Random().nextDouble;

  final Uri _baseUri;
  final http.Client _client;
  final Duration timeout;
  final Future<void> Function(Duration) _delay;
  final double Function() _rand;

  /// Largest wait a `Retry-After` header may impose; anything longer is cap.
  static const Duration _maxRetryAfter = Duration(seconds: 10);

  /// Base delays between the 4 attempts (3 retries); jittered ±20%.
  static const List<Duration> _retryBackoff = <Duration>[
    Duration(milliseconds: 500),
    Duration(milliseconds: 1500),
    Duration(seconds: 3),
  ];

  /// HTTP statuses that mean "try again shortly". Everything else (400, 401,
  /// 403, 404, …) is a decision, not a transient fault.
  static const Set<int> _retryableStatuses = <int>{
    408,
    425,
    429,
    500,
    502,
    503,
    504,
  };

  /// Keyed by `deviceId:role`; one in-flight refresh per ticket, ever.
  final Map<String, Future<RelayTicket>> _inflight =
      <String, Future<RelayTicket>>{};

  Uri get baseUri => _baseUri;

  /// `grant_type=platform`: the first exchange after login.
  ///
  /// [platformToken] is the ThinkBuddy OAuth **access token** (not the `sk-…`
  /// model-gateway token); the relay validates it against `/oauth/userinfo`.
  ///
  /// [phoneId] is **this phone's** stable device id. The relay requires it for
  /// every `role=phone` ticket (the token cannot tell which of the 4 paired
  /// phones is asking from `device_id`, which is the *desktop's* id on the
  /// second ticket), and rejects it with `400` on a `role=desktop` ticket, so
  /// the key is only ever written for `role == 'phone'`.
  Future<RelayTicket> exchangePlatformToken({
    required String platformToken,
    required String deviceId,
    String role = 'phone',
    String? phoneId,
  }) async {
    if (role == 'phone' && (phoneId == null || phoneId.isEmpty)) {
      // Fail before any HTTP: omitting `phone_id` makes the relay answer 400,
      // which would only surface at runtime as an opaque ticket failure.
      throw ArgumentError.value(
        phoneId,
        'phoneId',
        'phone_id is required for role=phone tickets',
      );
    }
    final key = '$deviceId:$role';
    return _singleFlight(
      key,
      () => _postWithRetry(
        RelayEndpoints.tokenUri(_baseUri),
        body: <String, Object?>{
          'grant_type': 'platform',
          'platform_token': platformToken,
          'device_id': deviceId,
          if (role == 'phone' && phoneId != null) 'phone_id': phoneId,
          'role': role,
        },
      ).then((json) => _ticketFromResponse(json, deviceId, role)),
    );
  }

  /// `grant_type=refresh`.
  ///
  /// `device_id`, `role` and `phone_id` are repeated deliberately: the relay
  /// answers `403` (`device_mismatch` / `role_mismatch` / `phone_mismatch`)
  /// when they disagree with the ticket, which surfaces "two devices crossed
  /// wires" instead of letting it hide. Like the platform grant, `phone_id`
  /// only exists on `role=phone` tickets.
  Future<RelayTicket> refresh(RelayTicket ticket, {String? phoneId}) async {
    if (ticket.role == 'phone' && (phoneId == null || phoneId.isEmpty)) {
      // Same contract as the platform grant: a phone ticket must name the
      // phone it belongs to.
      throw ArgumentError.value(
        phoneId,
        'phoneId',
        'phone_id is required for role=phone tickets',
      );
    }
    final key = '${ticket.deviceId}:${ticket.role}';
    return _singleFlight(
      key,
      () => _postWithRetry(
        RelayEndpoints.tokenUri(_baseUri),
        body: <String, Object?>{
          'grant_type': 'refresh',
          'refresh_token': ticket.refreshToken,
          'device_id': ticket.deviceId,
          if (ticket.role == 'phone' && phoneId != null) 'phone_id': phoneId,
          'role': ticket.role,
        },
      ).then((json) => _ticketFromResponse(json, ticket.deviceId, ticket.role)),
    );
  }

  /// Returns a ticket usable right now, renewing only when needed.
  ///
  /// [platformToken] is consulted only when the refresh token is dead, i.e.
  /// when the account has to prove itself again.
  Future<RelayTicket> ensureFresh({
    required String deviceId,
    required RelayTicket? cached,
    String role = 'phone',
    String? phoneId,
    DateTime? now,
    Future<String?> Function()? platformToken,
  }) async {
    final clock = now ?? DateTime.now();
    if (cached != null &&
        cached.deviceId == deviceId &&
        !cached.needsRefresh(clock)) {
      return cached;
    }
    if (cached != null && !cached.refreshExpired) {
      try {
        return await refresh(cached, phoneId: phoneId);
      } on RelayHttpException catch (error) {
        // A rotated-out refresh token, or a `phone_mismatch` (the ticket was
        // minted for another phone), is the only reason to fall back to a
        // fresh platform exchange; anything else is a real failure.
        if (!error.isCredentialRejection) rethrow;
      }
    }
    final token = await platformToken?.call();
    if (token == null || token.isEmpty) {
      throw const RelayHttpException(
        statusCode: 401,
        code: 'platform_token_unavailable',
        message: 'No signed-in ThinkBuddy account token to exchange.',
      );
    }
    return exchangePlatformToken(
      platformToken: token,
      deviceId: deviceId,
      role: role,
      phoneId: phoneId,
    );
  }

  /// `POST /relay/devices/{id}/connect` — needs a ticket scoped to *this phone*.
  ///
  /// The target desktop id is a path segment, never a body field: the ticket
  /// identifies the account and the phone, the path names the computer.
  Future<ConnectReceipt> connectWithoutCode({
    required String accessToken,
    required String deviceId,
    String phoneLabel = '',
  }) async {
    final label = phoneLabel.trim();
    final json = await _postWithRetry(
      RelayEndpoints.connectUri(_baseUri, deviceId),
      accessToken: accessToken,
      body: <String, Object?>{if (label.isNotEmpty) 'phone_label': label},
    );
    final connectedId = json['device_id'];
    if (connectedId is! String || connectedId.isEmpty) {
      throw const RelayHttpException(
        statusCode: 200,
        code: 'malformed_response',
        message: 'devices/connect returned no device_id',
      );
    }
    return ConnectReceipt(
      deviceId: connectedId,
      deviceName: json['device_name'] is String
          ? json['device_name'] as String
          : '',
      phoneId: json['phone_id'] is String ? json['phone_id'] as String : '',
      phoneLabel: json['phone_label'] is String
          ? json['phone_label'] as String
          : label,
      scopes: (json['scopes'] as List<Object?>? ?? const <Object?>[])
          .whereType<String>()
          .toList(growable: false),
      pairedAt: _parseIso(json['paired_at'] ?? json['created_at']),
    );
  }

  void close() => _client.close();

  // --- internals -----------------------------------------------------------

  Future<RelayTicket> _singleFlight(
    String key,
    Future<RelayTicket> Function() action,
  ) {
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = action();
    _inflight[key] = future;
    return future.whenComplete(() {
      if (identical(_inflight[key], future)) _inflight.remove(key);
    });
  }

  /// Runs [_post] up to 4 times (initial + 3 retries) for transient faults.
  ///
  /// Only `408/425/429/5xx` and network/timeout errors are retried; a 4xx
  /// decision is thrown immediately. The final failure rethrows the original
  /// exception untouched (same status/code/message). Callers keep this inside
  /// `_singleFlight`, so concurrent requests for one ticket share one chain.
  Future<Map<String, dynamic>> _postWithRetry(
    Uri uri, {
    required Map<String, Object?> body,
    String? accessToken,
  }) async {
    const maxAttempts = 4;
    for (var attempt = 0; ; attempt++) {
      final isLast = attempt >= maxAttempts - 1;
      try {
        return await _post(uri, body: body, accessToken: accessToken);
      } on RelayHttpException catch (error) {
        final retryable =
            _retryableStatuses.contains(error.statusCode) ||
            error.statusCode == 0; // timeout / network surfaced by [_post]
        if (!retryable || isLast) rethrow;
        await _delay(_retryDelay(attempt, error.retryAfter));
      } on TimeoutException {
        if (isLast) rethrow;
        await _delay(_retryDelay(attempt, null));
      } on SocketException {
        if (isLast) rethrow;
        await _delay(_retryDelay(attempt, null));
      } on http.ClientException {
        if (isLast) rethrow;
        await _delay(_retryDelay(attempt, null));
      }
    }
  }

  Duration _retryDelay(int attempt, Duration? retryAfter) {
    if (retryAfter != null) {
      return retryAfter > _maxRetryAfter ? _maxRetryAfter : retryAfter;
    }
    final index = attempt < _retryBackoff.length
        ? attempt
        : _retryBackoff.length - 1;
    final base = _retryBackoff[index];
    final jitter = 1 + (_rand() * 2 - 1) * 0.2;
    return Duration(milliseconds: (base.inMilliseconds * jitter).round());
  }

  static Duration? _parseRetryAfter(http.Response response) {
    final raw = response.headers['retry-after']?.trim();
    if (raw == null || raw.isEmpty) return null;
    final seconds = int.tryParse(raw);
    if (seconds == null) return null;
    if (seconds <= 0) return Duration.zero;
    final wait = Duration(seconds: seconds);
    return wait > _maxRetryAfter ? _maxRetryAfter : wait;
  }

  Future<Map<String, dynamic>> _post(
    Uri uri, {
    required Map<String, Object?> body,
    String? accessToken,
  }) async {
    final headers = <String, String>{
      'content-type': 'application/json',
      'accept': 'application/json',
      if (accessToken != null) 'authorization': 'Bearer $accessToken',
    };
    http.Response response;
    try {
      response = await _client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(timeout);
    } on TimeoutException {
      throw RelayHttpException(
        statusCode: 0,
        code: 'timeout',
        message: '${uri.path} timed out after ${timeout.inSeconds}s',
      );
    }
    final decoded = _decode(response.body);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      // Only status + relay code: bodies can echo request material back.
      final code = decoded['code'] is String
          ? decoded['code'] as String
          : response.reasonPhrase ?? 'http_${response.statusCode}';
      final message = decoded['message'] is String
          ? decoded['message'] as String
          : decoded['detail'] is String
          ? decoded['detail'] as String
          : '';
      FlutterLogger.log(
        'relay http ${response.statusCode} ${uri.path} code=$code',
        tag: 'RemoteRelay',
      );
      throw RelayHttpException(
        statusCode: response.statusCode,
        code: code,
        message: message,
        retryAfter: _parseRetryAfter(response),
      );
    }
    return decoded;
  }

  static Map<String, dynamic> _decode(String body) {
    if (body.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } on FormatException {
      return <String, dynamic>{};
    }
  }

  /// Builds a ticket from the snake_case token response.
  static RelayTicket _ticketFromResponse(
    Map<String, dynamic> json,
    String deviceId,
    String role,
  ) {
    final access = json['access_token'];
    final refresh = json['refresh_token'];
    if (access is! String || refresh is! String) {
      throw const RelayHttpException(
        statusCode: 200,
        code: 'malformed_response',
        message: 'token response is missing access_token/refresh_token',
      );
    }
    final now = DateTime.now();
    return RelayTicket(
      deviceId: json['device_id'] is String
          ? json['device_id'] as String
          : deviceId,
      role: json['role'] is String ? json['role'] as String : role,
      accessToken: access,
      refreshToken: refresh,
      accessExpiresAt: now.add(
        Duration(seconds: _seconds(json['expires_in'], fallback: 300)),
      ),
      refreshExpiresAt: now.add(
        Duration(
          seconds: _seconds(json['refresh_expires_in'], fallback: 90 * 86400),
        ),
      ),
      accountId: json['account_id'] is String
          ? json['account_id'] as String
          : '',
    );
  }

  static int _seconds(Object? value, {required int fallback}) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return fallback;
  }

  static DateTime _parseIso(Object? value) {
    if (value is String) {
      final parsed = DateTime.tryParse(value);
      if (parsed != null) return parsed.toUtc();
    }
    return DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  }
}
