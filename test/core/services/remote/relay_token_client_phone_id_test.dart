import 'dart:convert';

import 'package:Kelivo/core/models/relay_ticket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Pins the `phone_id` contract on `/relay/token`:
/// * a `role=phone` ticket (both platform grant and refresh) carries
///   `phone_id = this phone's id`;
/// * a `role=desktop` ticket never carries `phone_id` (the relay answers 400);
/// * a `403 phone_mismatch` on refresh is a credential rejection and falls
///   back to a fresh platform grant carrying `phone_id`.
void main() {
  Map<String, Object?> tokenReply(Map<String, dynamic> request, String tag) =>
      <String, Object?>{
        'access_token': 'access-$tag',
        'refresh_token': 'refresh-$tag',
        'expires_in': 300,
        'refresh_expires_in': 3600,
        'device_id': request['device_id'],
        'role': request['role'],
        'account_id': 'acct-1',
      };

  late List<Map<String, dynamic>> requests;

  RelayTokenClient buildClient(
    Future<http.Response> Function(Map<String, dynamic> body) handler,
  ) {
    return RelayTokenClient(
      baseUri: Uri.parse('https://relay.test'),
      httpClient: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        requests.add(body);
        expect(request.url.path, '/relay/token');
        return handler(body);
      }),
    );
  }

  http.Response ok(Map<String, dynamic> body, String tag) => http.Response(
    jsonEncode(tokenReply(body, tag)),
    200,
    headers: <String, String>{'content-type': 'application/json'},
  );

  setUp(() {
    requests = <Map<String, dynamic>>[];
  });

  test('platform grant for role=phone carries phone_id and device_id=phone', () async {
    final client = buildClient((body) async => ok(body, '1'));

    final ticket = await client.exchangePlatformToken(
      platformToken: 'pt-1',
      deviceId: 'phone-device-1',
      role: 'phone',
      phoneId: 'phone-device-1',
    );

    final body = requests.single;
    expect(body['grant_type'], 'platform');
    expect(body['platform_token'], 'pt-1');
    expect(body['role'], 'phone');
    expect(body['device_id'], 'phone-device-1');
    expect(body['phone_id'], 'phone-device-1');
    expect(ticket.accessToken, 'access-1');
    expect(ticket.deviceId, 'phone-device-1');
    expect(ticket.role, 'phone');
    client.close();
  });

  test('platform grant for role=desktop never writes phone_id', () async {
    final client = buildClient((body) async => ok(body, '1'));

    await client.exchangePlatformToken(
      platformToken: 'pt-1',
      deviceId: 'desktop-device-1',
      role: 'desktop',
      phoneId: 'phone-device-1',
    );

    final body = requests.single;
    expect(body['role'], 'desktop');
    expect(body['device_id'], 'desktop-device-1');
    expect(body.containsKey('phone_id'), isFalse);
    client.close();
  });

  test('refresh repeats phone_id for a phone ticket', () async {
    final client = buildClient((body) async => ok(body, '2'));
    final ticket = RelayTicket(
      deviceId: 'desktop-1',
      role: 'phone',
      accessToken: 'old-access',
      refreshToken: 'old-refresh',
      accessExpiresAt: DateTime.now().add(const Duration(minutes: 5)),
      refreshExpiresAt: DateTime.now().add(const Duration(days: 90)),
    );

    await client.refresh(ticket, phoneId: 'phone-device-1');

    final body = requests.single;
    expect(body['grant_type'], 'refresh');
    expect(body['refresh_token'], 'old-refresh');
    expect(body['device_id'], 'desktop-1');
    expect(body['role'], 'phone');
    expect(body['phone_id'], 'phone-device-1');
    client.close();
  });

  test('refresh omits phone_id for a desktop ticket', () async {
    final client = buildClient((body) async => ok(body, '2'));
    final ticket = RelayTicket(
      deviceId: 'desktop-1',
      role: 'desktop',
      accessToken: 'old-access',
      refreshToken: 'old-refresh',
      accessExpiresAt: DateTime.now().add(const Duration(minutes: 5)),
      refreshExpiresAt: DateTime.now().add(const Duration(days: 90)),
    );

    await client.refresh(ticket, phoneId: 'phone-device-1');

    expect(requests.single.containsKey('phone_id'), isFalse);
    client.close();
  });

  test('phone_mismatch 403 on refresh falls back to platform grant with phone_id', () async {
    final client = buildClient((body) async {
      if (body['grant_type'] == 'refresh') {
        return http.Response(
          jsonEncode(<String, Object?>{
            'code': 'phone_mismatch',
            'message': 'ticket was minted for another phone',
          }),
          403,
          headers: <String, String>{'content-type': 'application/json'},
        );
      }
      return ok(body, '2');
    });
    final stale = RelayTicket(
      deviceId: 'desktop-1',
      role: 'phone',
      accessToken: 'stale-access',
      refreshToken: 'stale-refresh',
      // Already needs refresh.
      accessExpiresAt: DateTime.now().subtract(const Duration(seconds: 5)),
      refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
    );

    final fresh = await client.ensureFresh(
      deviceId: 'desktop-1',
      cached: stale,
      role: 'phone',
      phoneId: 'phone-device-1',
      platformToken: () async => 'pt-2',
    );

    expect(requests, hasLength(2));
    expect(requests[0]['grant_type'], 'refresh');
    expect(requests[0]['phone_id'], 'phone-device-1');
    expect(requests[1]['grant_type'], 'platform');
    expect(requests[1]['phone_id'], 'phone-device-1');
    expect(requests[1]['platform_token'], 'pt-2');
    expect(requests[1]['device_id'], 'desktop-1');
    expect(requests[1]['role'], 'phone');
    expect(fresh.accessToken, 'access-2');
    expect(fresh.refreshToken, 'refresh-2');
    client.close();
  });

  test('a fresh cached ticket needs no network at all', () async {
    final client = buildClient((body) async => ok(body, '1'));
    final cached = RelayTicket(
      deviceId: 'desktop-1',
      role: 'phone',
      accessToken: 'still-good',
      refreshToken: 'refresh-0',
      accessExpiresAt: DateTime.now().add(const Duration(minutes: 4)),
      refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
    );

    final ticket = await client.ensureFresh(
      deviceId: 'desktop-1',
      cached: cached,
      role: 'phone',
      phoneId: 'phone-device-1',
      platformToken: () async => 'pt-1',
    );

    expect(ticket.accessToken, 'still-good');
    expect(requests, isEmpty);
    client.close();
  });

  test('role=phone without phone_id fails fast before any HTTP', () async {
    final client = buildClient((body) async => ok(body, '1'));
    final ticket = RelayTicket(
      deviceId: 'desktop-1',
      role: 'phone',
      accessToken: 'old-access',
      refreshToken: 'old-refresh',
      accessExpiresAt: DateTime.now().add(const Duration(minutes: 5)),
      refreshExpiresAt: DateTime.now().add(const Duration(days: 90)),
    );

    await expectLater(
      client.exchangePlatformToken(platformToken: 'pt-1', deviceId: 'phone-1'),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      client.refresh(ticket),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      client.refresh(ticket, phoneId: ''),
      throwsA(isA<ArgumentError>()),
    );
    expect(requests, isEmpty);
    client.close();
  });

  test('401/403 are credential rejections, other statuses are not', () {
    expect(
      const RelayHttpException(statusCode: 403, code: 'phone_mismatch', message: '')
          .isCredentialRejection,
      isTrue,
    );
    expect(
      const RelayHttpException(statusCode: 401, code: 'auth_failed', message: '')
          .isCredentialRejection,
      isTrue,
    );
    expect(
      const RelayHttpException(statusCode: 500, code: 'internal', message: '')
          .isCredentialRejection,
      isFalse,
    );
  });
}
