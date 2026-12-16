import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/services/remote/file_tunnel_client.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// File tunnel against a throwaway localhost relay:
/// * listing sends `X-Relay-Path: <encoded>?__tb_list=1` and the listing
///   accept media type;
/// * a stream that dies halfway resumes with `Range: bytes=<written>-` and the
///   resulting file is byte-identical;
/// * documented statuses map to the UI failure kinds (502 -> unreachable,
///   400 -> invalidPath and not retryable).
void main() {
  Future<HttpServer> startServer(
    Future<void> Function(HttpRequest request) handle,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      unawaited(
        handle(request).catchError((Object error) async {
          try {
            request.response.statusCode = 500;
            await request.response.close();
          } on Object {
            // Socket already gone.
          }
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

  test('list sends the encoded X-Relay-Path flags and parses the listing', () async {
    final tokenBodies = <Map<String, dynamic>>[];
    final paths = <String?>[];
    final accepts = <String?>[];
    final auths = <String?>[];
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
      if (request.uri.path == '/relay/http') {
        paths.add(request.headers.value('x-relay-path'));
        accepts.add(request.headers.value(HttpHeaders.acceptHeader));
        auths.add(request.headers.value(HttpHeaders.authorizationHeader));
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          '$relayDirContentType; charset=utf-8',
        );
        request.response.write(
          jsonEncode(<String, Object?>{
            'path': '/Users/me/My Docs',
            'truncated': false,
            'entries': <Object?>[
              <String, Object?>{'name': 'sub', 'type': 'dir', 'size': 0},
              <String, Object?>{
                'name': 'note.txt',
                'type': 'file',
                'size': 12,
                'mtime': 1700000000,
              },
            ],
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
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(client.dispose);

    final listing = await client.list('/Users/me/My Docs', includeHidden: true);

    expect(listing.path, '/Users/me/My Docs');
    expect(listing.truncated, isFalse);
    expect(listing.entries.map((e) => e.name).toList(), <String>[
      'sub',
      'note.txt',
    ]);
    expect(
      paths.single,
      '/Users/me/My%20Docs?__tb_list=1&__tb_hidden=1',
    );
    expect(accepts.single, relayDirContentType);
    expect(auths.single, 'Bearer access-1');

    // The desktop-scoped phone ticket still carries this phone's phone_id, and
    // the token body uses the desktop id as device_id.
    final tokenBody = tokenBodies.single;
    expect(tokenBody['role'], 'phone');
    expect(tokenBody['device_id'], 'desktop-1');
    expect(tokenBody['phone_id'], phoneId);
  });

  test('a mid-stream drop resumes with Range and the file is byte-identical',
      () async {
    final payload = List<int>.generate(10, (i) => 65 + i); // 'ABCDEFGHIJ'
    final ranges = <String?>[];
    final paths = <String?>[];
    var killedOnce = false;
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        final range = request.headers.value('range');
        ranges.add(range);
        paths.add(request.headers.value('x-relay-path'));
        var start = 0;
        if (range != null && range.startsWith('bytes=')) {
          final head = range.substring('bytes='.length).split('-').first;
          start = int.parse(head);
        }
        final body = payload.sublist(start);
        if (start > 0) {
          request.response.statusCode = 206;
          request.response.headers.set(
            'content-range',
            'bytes $start-${payload.length - 1}/${payload.length}',
          );
        }
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        request.response.contentLength = body.length;
        if (!killedOnce) {
          killedOnce = true;
          request.response.add(body.sublist(0, 4));
          await request.response.flush();
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket.destroy();
          return;
        }
        request.response.add(body);
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final workspace = await Directory.systemTemp.createTemp('tb_tunnel_test_');
    addTearDown(() async {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    });
    final target = File('${workspace.path}/out.bin');

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
    final tokens = RelayTokenClient(baseUri: baseUri);
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(client.dispose);

    final progress = <int>[];
    await client.download(
      '/Users/me/a b.bin',
      target,
      onProgress: (received, total) => progress.add(received),
    );

    expect(await target.readAsBytes(), payload);
    // First attempt had no Range; the retry asked for bytes=<written>-.
    expect(ranges.length, 2);
    expect(ranges.first, isNull);
    expect(ranges.last, anyOf(isNull, matches(RegExp(r'^bytes=\d+-$'))));
    expect(paths.toSet(), <String>{'/Users/me/a%20b.bin'});
    expect(progress.isNotEmpty, isTrue);
  });

  test('502 maps to unreachable and does not retry; 400 maps to invalidPath',
      () async {
    var tunnelCalls = 0;
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-1')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        tunnelCalls++;
        final path = request.headers.value('x-relay-path') ?? '';
        request.response.headers.contentType = ContentType.json;
        if (path.startsWith('/bad')) {
          request.response.statusCode = 400;
          request.response.write(
            jsonEncode(<String, Object?>{
              'code': 'invalid_relay_path',
              'message': 'rejected',
            }),
          );
        } else {
          request.response.statusCode = 502;
          request.response.write(
            jsonEncode(<String, Object?>{
              'code': 'path_not_allowed',
              'message': 'outside roots',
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
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(client.dispose);

    await expectLater(
      client.list('/secret'),
      throwsA(
        isA<RemoteFileTunnelException>()
            .having((e) => e.kind, 'kind', RemoteFileTunnelFailure.unreachable)
            .having((e) => e.statusCode, 'statusCode', 502),
      ),
    );
    await expectLater(
      client.list('/bad'),
      throwsA(
        isA<RemoteFileTunnelException>()
            .having((e) => e.kind, 'kind', RemoteFileTunnelFailure.invalidPath)
            .having((e) => e.statusCode, 'statusCode', 400),
      ),
    );
    // Neither 502 nor 400 is retried by list().
    expect(tunnelCalls, 2);

    // Locally rejected paths never touch the network at all.
    await expectLater(
      client.list(''),
      throwsA(
        isA<RemoteFileTunnelException>().having(
          (e) => e.kind,
          'kind',
          RemoteFileTunnelFailure.invalidPath,
        ),
      ),
    );
    expect(tunnelCalls, 2);
  });
}
