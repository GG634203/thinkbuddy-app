import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/features/remote/controllers/remote_controller.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Stand-in for `/ws/phone`: the test decides when frames arrive and when the
/// relay closes the socket.
class _FakeRelaySocket implements RelaySocket {
  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();

  @override
  String? get negotiatedProtocol => null;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<RelaySocketClose> get closed => _closed.future;

  @override
  void send(String frame) {}

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_closed.isCompleted) {
      _closed.complete(RelaySocketClose(code: code, reason: reason));
    }
    if (!_messages.isClosed) await _messages.close();
  }

  void serverClose(int code, [String reason = '']) {
    if (!_closed.isCompleted) {
      _closed.complete(RelaySocketClose(code: code, reason: reason));
    }
  }

  void emit(String raw) {
    if (!_messages.isClosed) _messages.add(raw);
  }
}

Future<void> settle([int rounds = 30]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String _hello() =>
    '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1",'
    '"server_time":1767579244}';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository repository;
  late Map<String, _FakeRelaySocket> sockets;
  late List<String> dialed;

  RemoteSessionService buildService({
    RelayTokenClient? tokenClient,
    Future<String?> Function()? platformToken,
    Future<RelayTarget> Function(String deviceId)? resolveTarget,
  }) => RemoteSessionService(
    repository: repository,
    ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    tokenClient:
        tokenClient ??
        RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
    platformToken: platformToken ?? () async => null,
    resolveTarget:
        resolveTarget ??
        (deviceId) async => RelayTarget(
          socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
          accessToken: 'access-token',
        ),
    connector: (uri, {headers = const {}, protocols = const []}) async {
      final id = uri.queryParameters['d']!;
      dialed.add(id);
      final socket = _FakeRelaySocket();
      sockets[id] = socket;
      return socket;
    },
  );

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = RemoteRepository(database);
    sockets = <String, _FakeRelaySocket>{};
    dialed = <String>[];
    await repository.upsertDesktop(
      deviceId: 'm_a',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
  });

  tearDown(() async {
    await database.close();
  });

  test(
    '4003 settles on idle with needsRepairing and connect does not redial',
    () async {
      final service = buildService();
      addTearDown(service.dispose);
      await service.connect('m_a');
      await settle();
      sockets['m_a']!.emit(_hello());
      await settle();
      expect(service.state, RemoteConnState.ready);

      sockets['m_a']!.serverClose(4003, 'pairing_revoked');
      await settle();

      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
      expect(service.lastError, RemoteSessionService.repairMessage);
      expect(dialed, <String>['m_a']);

      // A retry tap must stay a no-op on the network while revoked.
      await service.connect('m_a');
      await settle();
      expect(dialed, <String>['m_a']);
      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
    },
  );

  test(
    'a successful pair clears needsRepairing and the repair message',
    () async {
      var tokenRequests = 0;
      final httpClient = MockClient((request) async {
        if (request.url.path == '/relay/token') {
          tokenRequests++;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final deviceId = body['device_id'] as String;
          return http.Response(
            jsonEncode(<String, Object?>{
              'access_token': 'access-$deviceId',
              'refresh_token': 'refresh-$deviceId',
              'expires_in': 300,
              'refresh_expires_in': 90 * 86400,
              'device_id': deviceId,
              'role': 'phone',
              'account_id': 'acct-1',
            }),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/relay/pairing/verify') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'device_id': 'm_a',
              'phone_id': 'phone-id',
              'phone_label': 'phone',
              'scopes': <String>['remote.view', 'remote.answer'],
              'created_at': '2026-01-01T00:00:00Z',
            }),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        return http.Response('{"code":"not_found"}', 404);
      });
      final client = RelayTokenClient(
        baseUri: Uri.parse('https://relay.test'),
        httpClient: httpClient,
        delay: (_) async {},
      );
      final service = buildService(
        tokenClient: client,
        platformToken: () async => 'platform-token',
      );
      addTearDown(service.dispose);

      await service.connect('m_a');
      await settle();
      sockets['m_a']!.emit(_hello());
      await settle();
      sockets['m_a']!.serverClose(4003, 'pairing_revoked');
      await settle();
      expect(service.needsRepairing, isTrue);
      expect(service.lastError, RemoteSessionService.repairMessage);

      final desktop = await service.pair(code: '123456', phoneLabel: 'phone');
      await settle();

      expect(desktop.deviceId, 'm_a');
      expect(service.needsRepairing, isFalse);
      expect(service.lastError, isNot(RemoteSessionService.repairMessage));
      expect(tokenRequests, greaterThan(0));
      final rows = await repository.listDesktops();
      expect(rows.single.deviceId, 'm_a');
    },
  );

  test('unpairing clears needsRepairing as well', () async {
    final service = buildService();
    addTearDown(service.dispose);
    await service.connect('m_a');
    await settle();
    sockets['m_a']!.emit(_hello());
    await settle();
    sockets['m_a']!.serverClose(4003, 'pairing_revoked');
    await settle();
    expect(service.needsRepairing, isTrue);

    await service.unpair('m_a');
    await settle();

    expect(service.needsRepairing, isFalse);
    expect(service.lastError, isNot(RemoteSessionService.repairMessage));
    expect(await repository.findDesktop('m_a'), isNull);
  });

  test(
    'RemoteController.isRepairing only matches the revoked active desktop',
    () async {
      final service = buildService();
      addTearDown(service.dispose);
      final controller = RemoteController(
        session: service,
        repository: repository,
      );
      addTearDown(controller.dispose);

      // Never connected / no revoked pairing: nothing to repair.
      expect(controller.isRepairing('m_a'), isFalse);
      expect(service.activeDeviceId, isNull);

      await service.connect('m_a');
      await settle();
      sockets['m_a']!.emit(_hello());
      await settle();
      expect(controller.isRepairing('m_a'), isFalse);

      sockets['m_a']!.serverClose(4003, 'pairing_revoked');
      await settle();

      expect(service.needsRepairing, isTrue);
      expect(service.activeDeviceId, 'm_a');
      expect(controller.isRepairing('m_a'), isTrue);
      expect(controller.isRepairing('m_b'), isFalse);

      // A retry tap on the revoked desktop stays a no-op on the network.
      await controller.retry();
      await settle();
      expect(dialed, <String>['m_a']);
      expect(service.needsRepairing, isTrue);
      expect(service.state, RemoteConnState.idle);
    },
  );

  test(
    'relay.error pairing_revoked during handshake revokes; later 4003 is ignored',
    () async {
      final service = buildService();
      addTearDown(service.dispose);
      await service.connect('m_a');
      await settle();
      expect(service.state, RemoteConnState.transportOpen);

      final socket = sockets['m_a']!;
      socket.emit(
        '{"type":"relay.error","code":"pairing_revoked",'
        '"detail":"pairing revoked"}',
      );
      await settle();

      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
      expect(service.lastError, RemoteSessionService.repairMessage);
      expect(service.lastError, isNot(contains('pairing_revoked')));
      expect(service.lastError, isNot(contains('中继提示')));

      // The relay's follow-up close(4003) is harmless and changes nothing.
      socket.serverClose(4003, 'pairing_revoked');
      await settle();
      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
      expect(service.lastError, RemoteSessionService.repairMessage);
      expect(service.lastError, isNot(contains('中继提示：pairing_revoked')));

      // No backoff retry is scheduled: past the 1s first retry nothing dials.
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      await settle();
      expect(dialed, <String>['m_a']);

      // connect() again is ignored while revoked.
      await service.connect('m_a');
      await settle();
      expect(dialed, <String>['m_a']);
      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
    },
  );

  test(
    'relay.error pairing_revoked while ready revokes; retry and switch stay quiet',
    () async {
      final service = buildService();
      addTearDown(service.dispose);
      await service.connect('m_a');
      await settle();
      final socket = sockets['m_a']!;
      socket.emit(_hello());
      await settle();
      expect(service.state, RemoteConnState.ready);

      socket.emit(
        '{"type":"relay.error","code":"pairing_revoked",'
        '"detail":"pairing revoked"}',
      );
      await settle();

      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
      expect(service.activeDeviceId, 'm_a');
      expect(service.lastError, RemoteSessionService.repairMessage);
      expect(service.lastError, isNot(contains('pairing_revoked')));
      expect(service.lastError, isNot(contains('中继提示')));

      // The late 4003 from the relay is ignored (socket already torn down).
      socket.serverClose(4003, 'pairing_revoked');
      await settle();
      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);

      // Re-entering the same revoked desktop keeps the repair state.
      await service.switchDevice('m_a');
      await settle();
      expect(dialed, <String>['m_a']);
      expect(service.needsRepairing, isTrue);
      expect(service.lastError, RemoteSessionService.repairMessage);

      // Retry (connect) does not dial, and no backoff timer sneaks one in.
      await service.connect('m_a');
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      await settle();
      expect(dialed, <String>['m_a']);
      expect(service.state, RemoteConnState.idle);
      expect(service.needsRepairing, isTrue);
    },
  );

  test('other relay.error codes keep the 中继提示 message and do not revoke', () async {
    final service = buildService();
    addTearDown(service.dispose);
    await service.connect('m_a');
    await settle();
    sockets['m_a']!.emit(_hello());
    await settle();
    expect(service.state, RemoteConnState.ready);

    sockets['m_a']!.emit(
      '{"type":"relay.error","code":"device_offline","detail":"not on pod"}',
    );
    await settle();

    expect(service.needsRepairing, isFalse);
    expect(service.state, RemoteConnState.ready);
    expect(service.lastError, '中继提示：device_offline');
  });

  test(
    'after re-pairing the connection dials again and switching desktops clears revocation',
    () async {
      var tokenRequests = 0;
      final httpClient = MockClient((request) async {
        if (request.url.path == '/relay/token') {
          tokenRequests++;
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final deviceId = body['device_id'] as String;
          return http.Response(
            jsonEncode(<String, Object?>{
              'access_token': 'access-$deviceId',
              'refresh_token': 'refresh-$deviceId',
              'expires_in': 300,
              'refresh_expires_in': 90 * 86400,
              'device_id': deviceId,
              'role': 'phone',
              'account_id': 'acct-1',
            }),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        if (request.url.path == '/relay/pairing/verify') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'device_id': 'm_a',
              'phone_id': 'phone-id',
              'phone_label': 'phone',
              'scopes': <String>['remote.view', 'remote.answer'],
              'created_at': '2026-01-01T00:00:00Z',
            }),
            200,
            headers: const {'content-type': 'application/json'},
          );
        }
        return http.Response('{"code":"not_found"}', 404);
      });
      final client = RelayTokenClient(
        baseUri: Uri.parse('https://relay.test'),
        httpClient: httpClient,
        delay: (_) async {},
      );
      await repository.upsertDesktop(
        deviceId: 'm_b',
        name: '客厅电脑',
        platform: 'windows',
        pairedAt: DateTime(2026, 1, 2),
      );
      final service = buildService(
        tokenClient: client,
        platformToken: () async => 'platform-token',
      );
      addTearDown(service.dispose);

      await service.connect('m_a');
      await settle();
      sockets['m_a']!.emit(_hello());
      await settle();
      sockets['m_a']!.emit('{"type":"relay.error","code":"pairing_revoked"}');
      await settle();
      expect(service.needsRepairing, isTrue);
      expect(dialed, <String>['m_a']);

      // A different desktop's pairing is still valid: switching clears the
      // previous desktop's revoked flag and dials the new one.
      await service.switchDevice('m_b');
      await settle();
      expect(service.needsRepairing, isFalse);
      expect(service.lastError, isNull);
      expect(service.activeDeviceId, 'm_b');
      expect(dialed, <String>['m_a', 'm_b']);
      expect(service.state, isNot(RemoteConnState.idle));

      // Back to m_a revoked again, then re-pair: flag + message clear and the
      // connection can dial once more.
      sockets['m_b']!.emit('{"type":"relay.error","code":"pairing_revoked"}');
      await settle();
      await service.switchDevice('m_a');
      await settle();
      sockets['m_a']!.emit(_hello());
      await settle();
      sockets['m_a']!.emit('{"type":"relay.error","code":"pairing_revoked"}');
      await settle();
      expect(service.needsRepairing, isTrue);
      expect(service.lastError, RemoteSessionService.repairMessage);

      final desktop = await service.pair(code: '123456', phoneLabel: 'phone');
      await settle();
      expect(service.needsRepairing, isFalse);
      expect(service.lastError, isNot(RemoteSessionService.repairMessage));

      final dialsBefore = dialed.length;
      await service.switchDevice(desktop.deviceId);
      await settle();
      expect(dialed.length, dialsBefore + 1);
      expect(service.state, RemoteConnState.transportOpen);
      expect(service.needsRepairing, isFalse);
      expect(tokenRequests, greaterThan(0));
    },
  );
}
