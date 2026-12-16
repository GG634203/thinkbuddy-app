import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

import '../../models/relay_ticket.dart';
import '../logging/flutter_logger.dart';
import 'relay_token_client.dart';
import 'remote_config.dart';
import 'remote_ticket_store.dart';

/// One row of `GET /relay/devices`.
///
/// Every field is the server's answer, verbatim: [online] and [pod] come from
/// the same presence snapshot (so `online == false` always pairs with
/// `pod == null`), and [createdAt] is **first registration time** — it must
/// never be rendered as "last seen" (that is `relay.presence.ts`, stored
/// locally).
class RemoteDeviceSummary {
  const RemoteDeviceSummary({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.online,
    required this.pod,
    required this.createdAt,
  });

  final String deviceId;
  final String name;
  final String platform;
  final bool online;

  /// Relay pod holding the desktop; null exactly when [online] is false.
  final String? pod;

  /// First time the desktop was registered — not activity.
  final DateTime? createdAt;

  static RemoteDeviceSummary? tryParse(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    final deviceId = raw['device_id'];
    if (deviceId is! String || deviceId.isEmpty) return null;
    final createdAt = raw['created_at'];
    return RemoteDeviceSummary(
      deviceId: deviceId,
      name: raw['name'] is String ? raw['name'] as String : '',
      platform: raw['platform'] is String ? raw['platform'] as String : '',
      online: raw['online'] == true,
      pod: raw['pod'] is String ? raw['pod'] as String : null,
      createdAt: createdAt is String ? DateTime.tryParse(createdAt) : null,
    );
  }
}

/// How much the last `GET /relay/devices` can be trusted about presence.
enum RemoteDevicesAvailability {
  /// Never fetched on this page/process yet.
  unknown,

  /// The last fetch succeeded: the `online` flags are a fresh snapshot.
  available,

  /// The last fetch failed as a whole (relay `502 presence_unavailable`, a
  /// timeout, a dead network). Previously known flags are kept unchanged and
  /// the page shows "status unavailable" instead of pretending every desktop
  /// is offline.
  unavailable,
}

/// The whole request failed for a reason that says nothing about any single
/// desktop: a relay `502 presence_unavailable`, a timeout, or a dead network.
///
/// The caller must keep every previously known online flag and only mark the
/// status strip as unavailable — rendering "cannot tell" as "offline" is the
/// exact mistake the relay's `502` exists to prevent.
class RemoteDevicesUnavailableException implements Exception {
  const RemoteDevicesUnavailableException(this.reason);

  final String reason;

  @override
  String toString() => 'RemoteDevicesUnavailableException($reason)';
}

/// `GET /relay/devices` — the account's desktops plus their online snapshot.
///
/// Uses **this phone's own ticket** (`device_id = phone id`, `role = phone`):
/// the list is account-scoped, and the desktop-scoped ticket is meant for
/// `/ws/phone` and the file tunnel. Like every phone ticket it carries
/// `phone_id = phoneDeviceId()`.
class RemoteDevicesApi {
  RemoteDevicesApi({
    required RelayTokenClient tokens,
    required RemoteTicketStore store,
    required Uuid uuid,
    HttpClient? httpClient,
    Future<String?> Function() platformToken = currentPlatformAccessToken,
    this.timeout = const Duration(seconds: 10),
  }) : _tokens = tokens,
       _store = store,
       _uuid = uuid,
       _client = httpClient ?? HttpClient(),
       _platformToken = platformToken;

  final RelayTokenClient _tokens;
  final RemoteTicketStore _store;
  final Uuid _uuid;
  final HttpClient _client;
  final Future<String?> Function() _platformToken;
  final Duration timeout;

  Future<List<RemoteDeviceSummary>> list() async {
    final phoneId = await _store.phoneDeviceId();
    final trace = _uuid.v4();
    var ticket = await _phoneTicket(phoneId);
    var reply = await _get(ticket.accessToken, trace);
    if (reply.statusCode == 401) {
      // Access tickets live 300s; a stale cache gets one fresh mint and one
      // retry, then gives up rather than looping.
      FlutterLogger.log(
        'devices 401, re-minting phone ticket and retrying once trace=$trace',
        tag: 'RemoteRelay',
      );
      await _store.clear(phoneId, role: 'phone');
      ticket = await _phoneTicket(phoneId);
      reply = await _get(ticket.accessToken, trace);
    }

    final body = _decode(reply.body);
    // 502 (`presence_unavailable`) and every other non-2xx are *whole-request*
    // failures: none of them says which desktop is offline, so none of them may
    // rewrite an online flag.
    if (reply.statusCode < 200 || reply.statusCode >= 300) {
      final code = _codeOf(body) ?? 'http_${reply.statusCode}';
      FlutterLogger.log(
        'devices http ${reply.statusCode} code=$code trace=$trace',
        tag: 'RemoteRelay',
      );
      throw RemoteDevicesUnavailableException(code);
    }

    final rawDevices = body['devices'];
    if (rawDevices is! List) {
      throw const RemoteDevicesUnavailableException('malformed_response');
    }
    return rawDevices
        .map(RemoteDeviceSummary.tryParse)
        .whereType<RemoteDeviceSummary>()
        .toList(growable: false);
  }

  Future<RelayTicket> _phoneTicket(String phoneId) async {
    final cached = _store.load(phoneId, role: 'phone');
    final ticket = await _tokens.ensureFresh(
      deviceId: phoneId,
      cached: cached,
      role: 'phone',
      phoneId: phoneId,
      platformToken: _platformToken,
    );
    if (cached == null || cached.accessToken != ticket.accessToken) {
      await _store.save(ticket);
    }
    return ticket;
  }

  Future<_HttpReply> _get(String accessToken, String trace) async {
    final uri = RelayEndpoints.devicesUri(_tokens.baseUri);
    try {
      final request = await _client.getUrl(uri).timeout(timeout);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $accessToken');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      final response = await request.close().timeout(timeout);
      final body = await utf8.decodeStream(response).timeout(timeout);
      return _HttpReply(response.statusCode, body);
    } on TimeoutException {
      FlutterLogger.log('devices timed out trace=$trace', tag: 'RemoteRelay');
      throw const RemoteDevicesUnavailableException('timeout');
    } on Exception catch (error) {
      FlutterLogger.log(
        'devices network failure ${error.runtimeType} trace=$trace',
        tag: 'RemoteRelay',
      );
      throw RemoteDevicesUnavailableException('network:${error.runtimeType}');
    }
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

  static String? _codeOf(Map<String, dynamic> body) =>
      body['code'] is String ? body['code'] as String : null;

  void close() => _client.close(force: true);
}

class _HttpReply {
  const _HttpReply(this.statusCode, this.body);

  final int statusCode;
  final String body;
}
