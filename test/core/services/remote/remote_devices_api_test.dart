import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_devices_api.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

/// `GET /relay/devices` against a throwaway localhost relay:
/// * uses this phone's own ticket (`device_id = phone id`, `role = phone`) and
///   that ticket request carries `phone_id`;
/// * a 401 re-mints once and retries;
/// * a 502 `presence_unavailable` surfaces as [RemoteDevicesUnavailableException]
///   so the caller keeps old online flags instead of clearing them.
void main() {
  Future<HttpServer> startServer(
    Future<void> Function(HttpRequest request) handle,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      unawaited(
        handle(request).catchError((Object error) {
          // The test fails through its expectations; never leak an unhandled
          // async error from the server handler.
          request.response.statusCode = 500;
          return request.response.close();
        }),
      );
    });
    return server;
  }

  Map<String, Object?> tokenReply(Map<String, dynamic> body, String token) =>
      <String, Object?>{
        'access_token': token,
        'refresh_token': 'refresh-$token',
        'expires_in': 300,
        'refresh_expires_in': 3600,
        'device_id': body['device_id'],
        'role': body['role'],
        'account_id': 'acct-1',
      };

  List<Map<String, Object?>> devicesFixture() => <Map<String, Object?>>[
    <String, Object?>{
      'device_id': 'd-1',
      'name': '办公室台式',
      'platform': 'windows',
      'online': true,
      'pod': 'relay-p1',
      'created_at': '2026-01-02T03:04:05Z',
    },
    <String, Object?>{
      'device_id': 'd-2',
      'name': '书房',
      'platform': 'macos',
      'online': false,
      'pod': null,
      'created_at': '2026-01-03T03:04:05Z',
    },
    <String, Object?>{
      'device_id': 'd-3',
      'name': '',
      'platform': 'linux',
      'online': false,
      'created_at': '2026-01-04T03:04:05Z',
    },
    <String, Object?>{
      'device_id': 'd-4',
      'name': '笔记本',
      'platform': 'windows',
      'online': true,
      'pod': 'relay-p2',
      'created_at': '2026-01-05T03:04:05Z',
    },
  ];

  test('lists four devices with the phone ticket and caches it', () async {
    final tokenBodies = <Map<String, dynamic>>[];
    final authHeaders = <String?>[];
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        tokenBodies.add(body);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/devices') {
        authHeaders.add(request.headers.value(HttpHeaders.authorizationHeader));
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(<String, Object?>{'devices': devicesFixture()}),
        );
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    final phoneId = await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    final first = await api.list();
    final second = await api.list();

    // One token exchange: the phone ticket is cached, not re-minted per list.
    expect(tokenBodies, hasLength(1));
    final tokenBody = tokenBodies.single;
    expect(tokenBody['grant_type'], 'platform');
    expect(tokenBody['role'], 'phone');
    expect(tokenBody['device_id'], phoneId);
    expect(tokenBody['phone_id'], phoneId);
    expect(tokenBody['platform_token'], 'pt-1');
    expect(store.load(phoneId, role: 'phone')?.accessToken, 'access-1');

    expect(authHeaders, <String?>['Bearer access-1', 'Bearer access-1']);

    expect(first, hasLength(4));
    expect(first.map((d) => d.deviceId).toList(), <String>[
      'd-1',
      'd-2',
      'd-3',
      'd-4',
    ]);
    expect(first[0].online, isTrue);
    expect(first[0].pod, 'relay-p1');
    expect(first[1].online, isFalse);
    expect(first[1].pod, isNull);
    // Two calls agree: created_at is stable registration time, not activity.
    expect(
      second.map((d) => d.createdAt?.toUtc()).toList(),
      first.map((d) => d.createdAt?.toUtc()).toList(),
    );
    expect(first[0].createdAt, DateTime.utc(2026, 1, 2, 3, 4, 5));
  });

  test('a 401 clears the phone ticket, re-mints once and retries', () async {
    final tokenBodies = <Map<String, dynamic>>[];
    final authHeaders = <String?>[];
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        tokenBodies.add(body);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(tokenReply(body, 'access-${tokenBodies.length}')),
        );
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/devices') {
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        authHeaders.add(auth);
        request.response.headers.contentType = ContentType.json;
        if (auth == 'Bearer access-1') {
          request.response.statusCode = 401;
          request.response.write(
            jsonEncode(<String, Object?>{
              'code': 'auth_failed',
              'message': 'expired',
            }),
          );
        } else {
          request.response.write(
            jsonEncode(<String, Object?>{'devices': devicesFixture()}),
          );
        }
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    final phoneId = await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    final devices = await api.list();

    expect(devices, hasLength(4));
    expect(authHeaders, <String?>['Bearer access-1', 'Bearer access-2']);
    expect(tokenBodies, hasLength(2));
    for (final body in tokenBodies) {
      expect(body['role'], 'phone');
      expect(body['phone_id'], phoneId);
      expect(body['grant_type'], 'platform');
    }
    expect(store.load(phoneId, role: 'phone')?.accessToken, 'access-2');
  });

  test('502 presence_unavailable throws unavailable without retrying', () async {
    final tokenBodies = <Map<String, dynamic>>[];
    var devicesCalls = 0;
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        tokenBodies.add(body);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/devices') {
        devicesCalls++;
        request.response.statusCode = 502;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(<String, Object?>{
            'code': 'presence_unavailable',
            'message': 'presence store down',
          }),
        );
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    await expectLater(
      api.list(),
      throwsA(
        isA<RemoteDevicesUnavailableException>().having(
          (error) => error.reason,
          'reason',
          'presence_unavailable',
        ),
      ),
    );
    expect(devicesCalls, 1);
    expect(tokenBodies, hasLength(1));
  });

  test('a 200 without a devices list is unavailable/malformed', () async {
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(<String, Object?>{'devices': 'nope'}));
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    await expectLater(
      api.list(),
      throwsA(
        isA<RemoteDevicesUnavailableException>().having(
          (error) => error.reason,
          'reason',
          'malformed_response',
        ),
      ),
    );
  });

  test('connect POSTs /relay/devices/{id}/connect with the phone ticket and parses the receipt', () async {
    final methods = <String>[];
    final paths = <String>[];
    final authHeaders = <String?>[];
    final bodies = <Map<String, dynamic>>[];
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/devices/d-1/connect') {
        methods.add(request.method);
        paths.add(request.uri.path);
        authHeaders.add(request.headers.value(HttpHeaders.authorizationHeader));
        final raw = await utf8.decoder.bind(request).join();
        bodies.add(jsonDecode(raw) as Map<String, dynamic>);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(<String, Object?>{
            'device_id': 'd-1',
            'device_name': '书房电脑',
            'phone_id': 'p-1',
            'phone_label': '我的手机',
            'scopes': <String>['remote.view', 'remote.answer'],
            'paired_at': '2026-02-03T04:05:06Z',
          }),
        );
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    final phoneId = await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    final receipt = await api.connect('d-1', phoneLabel: '我的手机');

    expect(methods, <String>['POST']);
    expect(paths, <String>['/relay/devices/d-1/connect']);
    expect(authHeaders, <String?>['Bearer access-1']);
    expect(bodies.single['phone_label'], '我的手机');
    expect(store.load(phoneId, role: 'phone')?.accessToken, 'access-1');
    expect(receipt.deviceId, 'd-1');
    expect(receipt.deviceName, '书房电脑');
    expect(receipt.phoneId, 'p-1');
    expect(receipt.phoneLabel, '我的手机');
    expect(receipt.scopes, <String>['remote.view', 'remote.answer']);
    expect(receipt.pairedAt, DateTime.utc(2026, 2, 3, 4, 5, 6));
  });

  test('connect 403 remote_disabled and 404 device_not_found surface as RelayHttpException', () async {
    var status = 403;
    var code = 'remote_disabled';
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(<String, Object?>{'code': code, 'message': 'nope'}),
      );
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    await expectLater(
      api.connect('d-1'),
      throwsA(
        isA<RelayHttpException>()
            .having((e) => e.statusCode, 'statusCode', 403)
            .having((e) => e.code, 'code', 'remote_disabled'),
      ),
    );

    status = 404;
    code = 'device_not_found';
    await expectLater(
      api.connect('d-1'),
      throwsA(
        isA<RelayHttpException>()
            .having((e) => e.statusCode, 'statusCode', 404)
            .having((e) => e.code, 'code', 'device_not_found'),
      ),
    );
  });

  test('connect re-mints the phone ticket once on 401 and retries', () async {
    final tokenBodies = <Map<String, dynamic>>[];
    final authHeaders = <String?>[];
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        tokenBodies.add(body);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(tokenReply(body, 'access-${tokenBodies.length}')),
        );
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/devices/d-1/connect') {
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        authHeaders.add(auth);
        request.response.headers.contentType = ContentType.json;
        if (auth == 'Bearer access-1') {
          request.response.statusCode = 401;
          request.response.write(
            jsonEncode(<String, Object?>{'code': 'auth_failed'}),
          );
        } else {
          request.response.write(
            jsonEncode(<String, Object?>{
              'device_id': 'd-1',
              'device_name': '书房电脑',
              'phone_id': 'p-1',
              'phone_label': '',
              'scopes': <String>['remote.view'],
              'paired_at': '2026-02-03T04:05:06Z',
            }),
          );
        }
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    final phoneId = await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    final receipt = await api.connect('d-1');

    expect(receipt.deviceId, 'd-1');
    expect(authHeaders, <String?>['Bearer access-1', 'Bearer access-2']);
    expect(tokenBodies, hasLength(2));
    expect(tokenBodies.every((b) => b['role'] == 'phone'), isTrue);
    expect(store.load(phoneId, role: 'phone')?.accessToken, 'access-2');
  });

  test('list parses remote_enabled (default true) and last_seen_at', () async {
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(<String, Object?>{
          'devices': <Map<String, Object?>>[
            <String, Object?>{
              'device_id': 'd-1',
              'name': '书房电脑',
              'platform': 'windows',
              'online': false,
              'pod': null,
              'created_at': '2026-01-02T03:04:05Z',
              'remote_enabled': false,
              'last_seen_at': '2026-01-05T06:07:08Z',
            },
            <String, Object?>{
              'device_id': 'd-2',
              'name': '老中继设备',
              'platform': 'windows',
              'online': false,
              'pod': null,
              'created_at': '2026-01-02T03:04:05Z',
            },
          ],
        }),
      );
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final api = RemoteDevicesApi(
      tokens: tokens,
      store: store,
      uuid: const Uuid(),
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(api.close);

    final devices = await api.list();
    expect(devices, hasLength(2));
    expect(devices[0].remoteEnabled, isFalse);
    expect(devices[0].lastSeenAt, DateTime.utc(2026, 1, 5, 6, 7, 8));
    expect(devices[1].remoteEnabled, isTrue);
    expect(devices[1].lastSeenAt, isNull);
  });
}
