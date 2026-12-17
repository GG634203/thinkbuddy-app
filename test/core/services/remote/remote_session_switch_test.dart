import 'dart:async';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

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

  /// Simulates the relay closing the socket with [code] (e.g. 4029).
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

  RemoteSessionService buildService() => RemoteSessionService(
    repository: repository,
    ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
    platformToken: () async => null,
    resolveTarget: (deviceId) async => RelayTarget(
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
      name: 'A',
      platform: '',
      pairedAt: DateTime(2026, 1, 1),
    );
    await repository.upsertDesktop(
      deviceId: 'm_b',
      name: 'B',
      platform: '',
      pairedAt: DateTime(2026, 1, 2),
    );
  });

  tearDown(() async {
    await database.close();
  });

  // P2-1: 4029 is bound to the desktop's phone slots, not to the phone. A
  // switch to a different computer must clear the block and dial.
  test('4029 on one desktop does not block switching to another desktop', () async {
    final service = buildService();
    await service.connect('m_a');
    await settle();
    sockets['m_a']!.emit(_hello());
    await settle();
    expect(service.state, RemoteConnState.ready);

    sockets['m_a']!.serverClose(4029, 'phone_limit_exceeded');
    await settle();
    expect(service.state, RemoteConnState.blocked);
    expect(service.isBlocked, isTrue);

    await service.switchDevice('m_b');
    await settle();
    expect(service.isBlocked, isFalse);
    expect(service.activeDeviceId, 'm_b');
    expect(dialed, <String>['m_a', 'm_b']);

    sockets['m_b']!.emit(_hello());
    await settle();
    expect(service.state, RemoteConnState.ready);

    service.dispose();
  });

  test('the same desktop stays blocked until retryAfterBlock', () async {
    final service = buildService();
    await service.connect('m_a');
    await settle();
    sockets['m_a']!.emit(_hello());
    await settle();

    sockets['m_a']!.serverClose(4029, 'phone_limit_exceeded');
    await settle();
    expect(service.state, RemoteConnState.blocked);

    // Re-opening the same desktop is a no-op while blocked.
    await service.switchDevice('m_a');
    await settle();
    expect(service.state, RemoteConnState.blocked);
    expect(dialed, <String>['m_a']);

    await service.retryAfterBlock();
    await settle();
    expect(dialed, <String>['m_a', 'm_a']);
    expect(service.state, RemoteConnState.transportOpen);
    sockets['m_a']!.emit(_hello());
    await settle();
    expect(service.state, RemoteConnState.ready);
    expect(service.isBlocked, isFalse);

    service.dispose();
  });
}
