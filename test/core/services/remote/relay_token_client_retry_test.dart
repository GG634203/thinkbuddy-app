import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/models/relay_ticket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String _ticketJson({String deviceId = 'm_desktop'}) =>
    jsonEncode(<String, Object?>{
      'access_token': 'access-1',
      'refresh_token': 'refresh-1',
      'expires_in': 300,
      'refresh_expires_in': 90 * 86400,
      'device_id': deviceId,
      'role': 'phone',
      'account_id': 'acct-1',
    });

void main() {
  late List<Duration> delays;
  late int requests;

  RelayTokenClient buildClient(
    Future<http.Response> Function(http.Request request, int attempt) handler,
  ) => RelayTokenClient(
    baseUri: Uri.parse('https://relay.test'),
    httpClient: MockClient((request) async {
      final attempt = requests++;
      return handler(request, attempt);
    }),
    delay: (duration) async => delays.add(duration),
    // 0.5 keeps the jitter multiplier exactly 1.0 so the base table is visible.
    rand: () => 0.5,
  );

  Future<String> exchange(RelayTokenClient client) async {
    final ticket = await client.exchangePlatformToken(
      platformToken: 'platform-token',
      deviceId: 'm_desktop',
      phoneId: 'phone-1',
    );
    return ticket.accessToken;
  }

  setUp(() {
    delays = <Duration>[];
    requests = 0;
  });

  test(
    '429 three times then 200 succeeds after four requests and three waits',
    () async {
      final client = buildClient((request, attempt) async {
        if (attempt < 3) {
          return http.Response('{"code":"rate_limited"}', 429);
        }
        return http.Response(_ticketJson(), 200);
      });

      expect(await exchange(client), 'access-1');
      expect(requests, 4);
      expect(delays, hasLength(3));
      expect(delays, const <Duration>[
        Duration(milliseconds: 500),
        Duration(milliseconds: 1500),
        Duration(seconds: 3),
      ]);
      for (final wait in delays) {
        expect(wait, lessThanOrEqualTo(const Duration(seconds: 10)));
      }
    },
  );

  test('429 four times rethrows the original RelayHttpException', () async {
    final client = buildClient(
      (request, attempt) async =>
          http.Response('{"code":"rate_limited","message":"slow down"}', 429),
    );

    await expectLater(
      exchange(client),
      throwsA(
        isA<RelayHttpException>()
            .having((error) => error.statusCode, 'statusCode', 429)
            .having((error) => error.code, 'code', 'rate_limited')
            .having((error) => error.message, 'message', 'slow down'),
      ),
    );
    expect(requests, 4);
    expect(delays, hasLength(3));
  });

  test('Retry-After is honored without jitter', () async {
    final client = buildClient((request, attempt) async {
      if (attempt == 0) {
        return http.Response(
          '{"code":"rate_limited"}',
          429,
          headers: const <String, String>{'retry-after': '7'},
        );
      }
      return http.Response(_ticketJson(), 200);
    });

    expect(await exchange(client), 'access-1');
    expect(requests, 2);
    expect(delays, const <Duration>[Duration(seconds: 7)]);
  });

  test('Retry-After longer than 10s is capped at 10s', () async {
    final client = buildClient((request, attempt) async {
      if (attempt == 0) {
        return http.Response(
          '{"code":"rate_limited"}',
          429,
          headers: const <String, String>{'retry-after': '30'},
        );
      }
      return http.Response(_ticketJson(), 200);
    });

    expect(await exchange(client), 'access-1');
    expect(requests, 2);
    expect(delays, const <Duration>[Duration(seconds: 10)]);
  });

  test('503 then 200 uses two requests', () async {
    final client = buildClient((request, attempt) async {
      if (attempt == 0) {
        return http.Response('{"code":"unavailable"}', 503);
      }
      return http.Response(_ticketJson(), 200);
    });

    expect(await exchange(client), 'access-1');
    expect(requests, 2);
    expect(delays, hasLength(1));
  });

  test('400 is a decision and is thrown after one request', () async {
    final client = buildClient(
      (request, attempt) async =>
          http.Response('{"code":"invalid_request","message":"bad"}', 400),
    );

    await expectLater(
      exchange(client),
      throwsA(
        isA<RelayHttpException>().having(
          (error) => error.statusCode,
          'statusCode',
          400,
        ),
      ),
    );
    expect(requests, 1);
    expect(delays, isEmpty);
  });

  test('a timeout is retried like a transient fault', () async {
    final client = buildClient((request, attempt) async {
      if (attempt == 0) throw TimeoutException('slow');
      return http.Response(_ticketJson(), 200);
    });

    expect(await exchange(client), 'access-1');
    expect(requests, 2);
    expect(delays, hasLength(1));
  });

  test('concurrent ensureFresh calls share one retry chain', () async {
    final client = buildClient((request, attempt) async {
      if (attempt < 3) {
        return http.Response('{"code":"rate_limited"}', 429);
      }
      return http.Response(_ticketJson(), 200);
    });

    final results = await Future.wait(<Future<RelayTicket>>[
      client.ensureFresh(
        deviceId: 'm_desktop',
        cached: null,
        phoneId: 'phone-1',
        platformToken: () async => 'platform-token',
      ),
      client.ensureFresh(
        deviceId: 'm_desktop',
        cached: null,
        phoneId: 'phone-1',
        platformToken: () async => 'platform-token',
      ),
    ]);

    expect(results[0].accessToken, 'access-1');
    expect(results[1].accessToken, 'access-1');
    // One chain of four requests, not two chains of eight.
    expect(requests, 4);
    expect(delays, hasLength(3));
  });
}
