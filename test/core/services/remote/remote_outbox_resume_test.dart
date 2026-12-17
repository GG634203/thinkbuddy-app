import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stand-in for `/ws/phone`: records every frame the app wrote.
class _FakeRelaySocket implements RelaySocket {
  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();

  final List<String> sent = <String>[];

  @override
  String? get negotiatedProtocol => null;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<RelaySocketClose> get closed => _closed.future;

  @override
  void send(String frame) => sent.add(frame);

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_closed.isCompleted) {
      _closed.complete(RelaySocketClose(code: code, reason: reason));
    }
    if (!_messages.isClosed) await _messages.close();
  }

  void emit(String raw) {
    if (!_messages.isClosed) _messages.add(raw);
  }
}

Future<void> settle([int rounds = 60]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String _hello() =>
    '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1",'
    '"server_time":1767579244}';

String _content({
  required int seq,
  required String turnId,
  String text = 'x',
}) =>
    '{"type":"content","seq":$seq,"turn_id":"$turnId",'
    '"session_id":"s_1","content":"$text","timestamp":1767579244.812,'
    '"protocol_version":"2.0"}';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository repository;
  late List<_FakeRelaySocket> sockets;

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
      final socket = _FakeRelaySocket();
      sockets.add(socket);
      return socket;
    },
  );

  Future<RemoteSessionService> readyService() async {
    final service = buildService();
    await service.connect('m_desktop');
    await settle();
    sockets.last.emit(_hello());
    await settle();
    expect(service.state, RemoteConnState.ready);
    return service;
  }

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = RemoteRepository(database);
    sockets = <_FakeRelaySocket>[];
    await repository.upsertDesktop(
      deviceId: 'm_desktop',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
  });

  tearDown(() async {
    await database.close();
  });

  test('a start_turn replays byte-for-byte with the same client_submission_id '
      'after the process is killed', () async {
    final first = await readyService();
    await first.send('hi');
    await settle();

    final pending = await repository.pendingCommands('m_desktop');
    expect(pending, hasLength(1));
    final command = pending.single;
    final decoded = jsonDecode(command.frameJson) as Map<String, dynamic>;
    expect(decoded['type'], 'start_turn');
    expect(decoded['content'], 'hi');
    expect(decoded['client_submission_id'], command.commandId);
    // The live send and the outbox row are the same bytes.
    expect(sockets.last.sent, <String>[command.frameJson]);

    // Process killed: the next instance finds only the Drift row.
    first.dispose();
    await settle();

    final second = buildService();
    addTearDown(second.dispose);
    await second.connect('m_desktop');
    await settle();
    expect(sockets, hasLength(2));
    sockets.last.emit(_hello());
    await settle();

    final sent = sockets.last.sent;
    expect(sent, <String>[command.frameJson]);
    final replayed = jsonDecode(sent.first) as Map<String, dynamic>;
    expect(replayed['client_submission_id'], decoded['client_submission_id']);
    // The key appears exactly once: the desktop deduplicates on it.
    final ids = sent
        .map(
          (frame) =>
              (jsonDecode(frame)
                  as Map<String, dynamic>)['client_submission_id'],
        )
        .where((id) => id == command.commandId)
        .toList();
    expect(ids, hasLength(1));
    // The row stays until the desktop proves acceptance with a real event.
    expect(await repository.pendingCommands('m_desktop'), hasLength(1));
  });

  test(
    'the first real stream event clears the start_turn outbox row',
    () async {
      final service = await readyService();
      addTearDown(service.dispose);
      await service.send('hi');
      await settle();
      expect(await repository.pendingCommands('m_desktop'), hasLength(1));

      sockets.last.emit(_content(seq: 1, turnId: 't1'));
      await settle();

      expect(await repository.pendingCommands('m_desktop'), isEmpty);
    },
  );

  test(
    'a protocol_error clears the row unless the error is transient',
    () async {
      final service = await readyService();
      addTearDown(service.dispose);
      await service.send('hi');
      await settle();

      sockets.last.emit(
        '{"type":"protocol_error","error_code":"coordination_unavailable",'
        '"message":"busy","retryable":true}',
      );
      await settle();
      expect(service.lastError, 'busy');
      expect(await repository.pendingCommands('m_desktop'), hasLength(1));

      sockets.last.emit(
        '{"type":"protocol_error","error_code":"invalid_frame",'
        '"message":"bad frame","retryable":false}',
      );
      await settle();
      expect(service.lastError, 'bad frame');
      expect(await repository.pendingCommands('m_desktop'), isEmpty);
    },
  );

  test('queued commands replay in createdAt order', () async {
    const cancelFirst = '{"type":"cancel_turn","command_id":"c1"}';
    const startSecond =
        '{"type":"start_turn","client_submission_id":"s2","content":"hi"}';
    const cancelThird = '{"type":"cancel_turn","command_id":"c3"}';
    await repository.enqueueCommand(
      commandId: 'c1',
      deviceId: 'm_desktop',
      frameJson: cancelFirst,
      createdAt: DateTime(2026, 1, 1, 0, 0, 1),
    );
    await repository.enqueueCommand(
      commandId: 's2',
      deviceId: 'm_desktop',
      frameJson: startSecond,
      createdAt: DateTime(2026, 1, 1, 0, 0, 2),
    );
    await repository.enqueueCommand(
      commandId: 'c3',
      deviceId: 'm_desktop',
      frameJson: cancelThird,
      createdAt: DateTime(2026, 1, 1, 0, 0, 3),
    );

    final service = await readyService();
    addTearDown(service.dispose);

    expect(sockets.last.sent, <String>[cancelFirst, startSecond, cancelThird]);
  });

  test(
    'cancel ack: accepted deletes the row, rejected marks it acked',
    () async {
      final service = await readyService();
      addTearDown(service.dispose);
      await service.send('hi');
      sockets.last.emit(_content(seq: 1, turnId: 't1'));
      await settle();
      expect(await repository.pendingCommands('m_desktop'), isEmpty);

      await service.cancel();
      await settle();
      final firstCancel = (await repository.pendingCommands(
        'm_desktop',
      )).single;
      final cancelFrame =
          jsonDecode(firstCancel.frameJson) as Map<String, dynamic>;
      expect(cancelFrame['type'], 'cancel_turn');
      expect(cancelFrame['turn_id'], 't1');
      expect(cancelFrame['command_id'], firstCancel.commandId);

      sockets.last.emit(
        jsonEncode(<String, Object?>{
          'type': 'command_ack',
          'command_id': firstCancel.commandId,
          'command_type': 'cancel_turn',
          'accepted': true,
          'turn_id': 't1',
        }),
      );
      await settle();
      expect(await repository.pendingCommands('m_desktop'), isEmpty);

      await service.cancel();
      await settle();
      final rejected = (await repository.pendingCommands('m_desktop')).single;
      sockets.last.emit(
        jsonEncode(<String, Object?>{
          'type': 'command_ack',
          'command_id': rejected.commandId,
          'command_type': 'cancel_turn',
          'accepted': false,
          'error_code': 'turn_not_found',
        }),
      );
      await settle();
      // Marked acked: never replayed, even though the row is kept for diagnosis.
      expect(await repository.pendingCommands('m_desktop'), isEmpty);
    },
  );

  test(
    'done still clears the pending start_turn when no event arrived first',
    () async {
      final service = await readyService();
      addTearDown(service.dispose);
      await service.send('hi');
      await settle();
      expect(await repository.pendingCommands('m_desktop'), hasLength(1));

      sockets.last.emit('{"type":"done","seq":0,"turn_id":"","session_id":""}');
      await settle();

      expect(await repository.pendingCommands('m_desktop'), isEmpty);
    },
  );
}
