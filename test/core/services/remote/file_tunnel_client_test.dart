import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/services/remote/file_tunnel_client.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/features/remote/pages/remote_files_page.dart';
import 'package:flutter_test/flutter_test.dart';

/// File tunnel against a throwaway localhost relay:
/// * listing sends `X-Relay-Path: <encoded>?__tb_list=1` and the listing
///   accept media type;
/// * a stream that dies halfway resumes with `Range: bytes=<written>-` and the
///   resulting file is byte-identical;
/// * documented statuses map to the UI failure kinds (502 -> unreachable,
///   400 -> invalidPath and not retryable).
void main() {
  group('RelayEndpoints.fileTunnelUri', () {
    test('puts d=<desktop id> on /relay/http for ingress affinity', () {
      expect(
        RelayEndpoints.fileTunnelUri(Uri.parse('https://relay.test'), 'desk-9'),
        Uri.parse('https://relay.test/relay/http?d=desk-9'),
      );
      // Base path/query are replaced; scheme, host and port are preserved.
      expect(
        RelayEndpoints.fileTunnelUri(
          Uri.parse('https://relay.test:8443/prefix?old=1'),
          'desktop-1',
        ).toString(),
        'https://relay.test:8443/relay/http?d=desktop-1',
      );
      // Same `d` as the phone socket so both hash to the same relay pod.
      final base = Uri.parse('https://relay.test');
      expect(
        RelayEndpoints.fileTunnelUri(base, 'desktop-1').queryParameters['d'],
        RelayEndpoints.phoneSocketUri(base, 'desktop-1').queryParameters['d'],
      );
    });
  });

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
    final tunnelDs = <String?>[];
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
        tunnelDs.add(request.uri.queryParameters['d']);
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
    expect(tunnelDs.single, 'desktop-1');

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

  // P1-2: a 64 KiB Range probe is not the whole image. The preview helper must
  // probe first, then fetch the full response so `Image.file` gets all bytes.
  test('a 100 KiB image preview probes 64 KiB then fetches the full body', () async {
    final payload = List<int>.generate(100 * 1024, (i) => i & 0xff);
    final ranges = <String?>[];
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
        var start = 0;
        var end = payload.length - 1;
        if (range != null) {
          final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
          start = int.parse(match!.group(1)!);
          final rawEnd = match.group(2)!;
          if (rawEnd.isNotEmpty) {
            final parsedEnd = int.parse(rawEnd);
            if (parsedEnd < end) end = parsedEnd;
          }
          request.response.statusCode = 206;
          request.response.headers.set(
            'content-range',
            'bytes $start-$end/${payload.length}',
          );
        }
        request.response.headers.set(HttpHeaders.contentTypeHeader, 'image/png');
        final body = payload.sublist(start, end + 1);
        request.response.contentLength = body.length;
        request.response.add(body);
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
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

    final handle = await openRemotePreviewHandle(client, '/Users/me/pic.png');
    expect(handle.contentType, 'image/png');
    expect(handle.isImage, isTrue);
    expect(handle.totalBytes, payload.length);

    final bytes = <int>[];
    await for (final chunk in handle.bytes) {
      bytes.addAll(chunk);
    }
    await handle.cancel();

    expect(ranges, hasLength(2));
    expect(ranges.first, 'bytes=0-65535');
    expect(ranges.last, anyOf(isNull, 'bytes=0-'));
    expect(bytes.length, 100 * 1024);
    expect(bytes, payload);
  });

  test('a 0-byte text file falls back past a 416 and previews as empty', () async {
    final ranges = <String?>[];
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-2')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        final range = request.headers.value('range');
        ranges.add(range);
        if (range != null) {
          request.response.statusCode = 416;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode(<String, Object?>{'code': 'range_not_satisfiable'}),
          );
          await request.response.close();
          return;
        }
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'text/plain; charset=utf-8',
        );
        request.response.contentLength = 0;
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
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

    final handle = await openRemotePreviewHandle(client, '/Users/me/empty.txt');
    expect(handle.isText, isTrue);
    expect(handle.totalBytes, 0);
    final preview = await handle.readPrefix(remotePreviewBytes);
    expect(preview, isEmpty);
    await handle.cancel();
    expect(ranges, <String?>['bytes=0-65535', null]);
  });

  // P1-3: a body that stops mid-stream must not spin forever; the idle timeout
  // aborts the connection and the disk length becomes the resume offset.
  test('download times out a stalled body, keeps the bytes and stays retryable', () async {
    final payload = List<int>.generate(10, (i) => 65 + i);
    final ranges = <String?>[];
    final hang = Completer<void>();
    addTearDown(() {
      if (!hang.isCompleted) hang.complete();
    });
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-3')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        ranges.add(request.headers.value('range'));
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/octet-stream',
        );
        request.response.contentLength = payload.length;
        request.response.add(payload.sublist(0, 3));
        await request.response.flush();
        await hang.future;
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));

    final workspace = await Directory.systemTemp.createTemp('tb_tunnel_timeout_');
    addTearDown(() async {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    });
    final target = File('${workspace.path}/out.bin');

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
      bodyIdleTimeout: const Duration(milliseconds: 200),
      maxAttempts: 1,
    );
    addTearDown(client.dispose);

    final watch = Stopwatch()..start();
    await expectLater(
      client.download('/Users/me/a b.bin', target),
      throwsA(
        isA<RemoteFileTunnelException>()
            .having(
              (e) => e.kind,
              'kind',
              RemoteFileTunnelFailure.desktopTimeout,
            )
            .having((e) => e.retryable, 'retryable', isTrue),
      ),
    );
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect(await target.length(), 3);
    expect(ranges, <String?>[null]);
  });

  test('download resumes from the on-disk offset after a body idle timeout', () async {
    final payload = List<int>.generate(10, (i) => 65 + i);
    final ranges = <String?>[];
    final hang = Completer<void>();
    addTearDown(() {
      if (!hang.isCompleted) hang.complete();
    });
    var stalledOnce = false;
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-4')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        final range = request.headers.value('range');
        ranges.add(range);
        var start = 0;
        if (range != null && range.startsWith('bytes=')) {
          start = int.parse(range.substring('bytes='.length).split('-').first);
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
        if (!stalledOnce) {
          stalledOnce = true;
          request.response.add(body.sublist(0, 3));
          await request.response.flush();
          await hang.future;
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

    final workspace = await Directory.systemTemp.createTemp('tb_tunnel_resume_');
    addTearDown(() async {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    });
    final target = File('${workspace.path}/out.bin');

    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
      bodyIdleTimeout: const Duration(milliseconds: 200),
      maxAttempts: 3,
    );
    addTearDown(client.dispose);

    final watch = Stopwatch()..start();
    await client.download('/Users/me/a b.bin', target);
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    expect(await target.readAsBytes(), payload);
    expect(ranges, <String?>[null, 'bytes=3-']);
  });

  test('readPrefix times out on a stalled body with a retryable timeout', () async {
    final hang = Completer<void>();
    addTearDown(() {
      if (!hang.isCompleted) hang.complete();
    });
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-5')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        request.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'text/plain; charset=utf-8',
        );
        request.response.contentLength = 100;
        request.response.add(utf8.encode('abc'));
        await request.response.flush();
        await hang.future;
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
      bodyIdleTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(client.dispose);

    final handle = await client.open('/Users/me/a.txt');
    expect(handle.isText, isTrue);
    final watch = Stopwatch()..start();
    await expectLater(
      handle.readPrefix(remotePreviewBytes),
      throwsA(
        isA<RemoteFileTunnelException>()
            .having(
              (e) => e.kind,
              'kind',
              RemoteFileTunnelFailure.desktopTimeout,
            )
            .having((e) => e.retryable, 'retryable', isTrue),
      ),
    );
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    await handle.cancel();
  });

  test('an image body times out when the desktop stops mid-stream', () async {
    final hang = Completer<void>();
    addTearDown(() {
      if (!hang.isCompleted) hang.complete();
    });
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-6')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        request.response.headers.set(HttpHeaders.contentTypeHeader, 'image/png');
        request.response.contentLength = 100;
        request.response.add(<int>[1, 2, 3]);
        await request.response.flush();
        await hang.future;
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
    addTearDown(() => server.close(force: true));
    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-1',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
      bodyIdleTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(client.dispose);

    final handle = await client.open('/Users/me/pic.png');
    expect(handle.isImage, isTrue);
    expect(handle.totalBytes, 100);
    final watch = Stopwatch()..start();
    await expectLater(
      handle.bytes.toList(),
      throwsA(
        isA<RemoteFileTunnelException>().having(
          (e) => e.kind,
          'kind',
          RemoteFileTunnelFailure.desktopTimeout,
        ),
      ),
    );
    watch.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    await handle.cancel();
  });

  // P2-2: 403 pairing_revoked must not be collapsed into a generic retryable
  // authorization failure.
  test('403 pairing_revoked maps to pairingRevoked and is not retried', () async {
    var tunnelCalls = 0;
    final server = await startServer((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = jsonDecode(raw) as Map<String, dynamic>;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(tokenReply(body, 'access-7')));
        await request.response.close();
        return;
      }
      if (request.uri.path == '/relay/http') {
        tunnelCalls++;
        final path = request.headers.value('x-relay-path') ?? '';
        request.response.statusCode = 403;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(<String, Object?>{
            'code': path.startsWith('/revoked')
                ? 'pairing_revoked'
                : 'role_mismatch',
            'message': 'denied',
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
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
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
      client.list('/revoked'),
      throwsA(
        isA<RemoteFileTunnelException>()
            .having(
              (e) => e.kind,
              'kind',
              RemoteFileTunnelFailure.pairingRevoked,
            )
            .having((e) => e.statusCode, 'statusCode', 403)
            .having((e) => e.retryable, 'retryable', isFalse),
      ),
    );
    await expectLater(
      client.list('/other'),
      throwsA(
        isA<RemoteFileTunnelException>()
            .having(
              (e) => e.kind,
              'kind',
              RemoteFileTunnelFailure.unauthorized,
            )
            .having((e) => e.statusCode, 'statusCode', 403),
      ),
    );
    expect(tunnelCalls, 2);
  });

  // Ingress hashes `/relay/http` by `$arg_d` to pick the pod holding the
  // desktop's WebSocket: without `?d=<desktop id>` the request can land on a
  // pod with no desktop in its ConnectionRegistry and the relay answers 502
  // `device_offline` (shown as "无法访问该文件"). Every tunnel call must carry it.
  test('list/open/download requests carry d=<desktop id> on /relay/http', () async {
    final recordedUris = <Uri>[];
    final payload = utf8.encode('hello tunnel');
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
        recordedUris.add(request.uri);
        final path = request.headers.value('x-relay-path') ?? '';
        if (path.contains('__tb_list=1')) {
          request.response.headers.set(
            HttpHeaders.contentTypeHeader,
            '$relayDirContentType; charset=utf-8',
          );
          request.response.write(
            jsonEncode(<String, Object?>{
              'path': '/',
              'truncated': false,
              'entries': <Object?>[
                <String, Object?>{'name': 'a.txt', 'type': 'file', 'size': 12},
              ],
            }),
          );
        } else {
          request.response.headers.set(
            HttpHeaders.contentTypeHeader,
            'application/octet-stream',
          );
          request.response.contentLength = payload.length;
          request.response.add(payload);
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
    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(tokens.close);
    final store = RemoteTicketStore(store: InMemoryRelayKeyValueStore());
    await store.phoneDeviceId();
    final client = RemoteFileTunnelClient(
      tokens: tokens,
      store: store,
      deviceId: 'desktop-42',
      httpClient: httpClient,
      platformToken: () async => 'pt-1',
    );
    addTearDown(client.dispose);

    final listing = await client.list('/');
    expect(listing.entries.single.name, 'a.txt');
    final handle = await client.open('/a.txt');
    await handle.cancel();
    final dir = await Directory.systemTemp.createTemp('tb_tunnel_d_');
    addTearDown(() => dir.delete(recursive: true));
    final target = File('${dir.path}${Platform.pathSeparator}a.txt');
    await client.download('/a.txt', target);
    expect(await target.readAsString(), 'hello tunnel');

    expect(recordedUris.length, greaterThanOrEqualTo(3));
    for (final uri in recordedUris) {
      expect(uri.path, '/relay/http');
      expect(uri.queryParameters['d'], 'desktop-42');
    }
  });
}
