import 'dart:async';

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

/// Stand-in for `/ws/phone`: the test decides what arrives and when it dies.
class _FakeRelaySocket implements RelaySocket {
  _FakeRelaySocket();

  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();

  /// Every frame the app wrote, in order.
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

/// Lets the service's own microtasks (Drift reads, cursor writes) settle.
Future<void> settle([int rounds = 30]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String _hello() =>
    '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1",'
    '"server_time":1767579244}';

String _content({required int seq, required String turnId, String text = 'x'}) =>
    '{"type":"content","seq":$seq,"turn_id":"$turnId",'
    '"session_id":"s_1","content":"$text","timestamp":1767579244.812,'
    '"protocol_version":"2.0"}';

String _done({required int seq, required String turnId}) =>
    '{"type":"done","seq":$seq,"turn_id":"$turnId","session_id":"s_1",'
    '"timestamp":1767579244.9,"protocol_version":"2.0"}';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository repository;
  late _FakeRelaySocket socket;

  /// A service wired to the fake socket, with ticket exchange short-circuited:
  /// the resume path must be testable without HTTP.
  RemoteSessionService buildService() => RemoteSessionService(
    repository: repository,
    ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
    platformToken: () async => null,
    resolveTarget: (deviceId) async => RelayTarget(
      socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
      accessToken: 'access-token',
    ),
    connector: (uri, {headers = const {}, protocols = const []}) async => socket,
  );

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = RemoteRepository(database);
    socket = _FakeRelaySocket();
    await repository.upsertDesktop(
      deviceId: 'm_desktop',
      name: '',
      platform: '',
      pairedAt: DateTime.now(),
    );
  });

  tearDown(() async {
    await socket.close(1000, 'test_done');
    await database.close();
  });

  test('a fresh process resumes the unfinished turn from after_seq=lastSeq',
      () async {
    // State left behind by the process that died mid-answer: 41 events of turn
    // t_1 were rendered before the app was killed.
    await repository.saveCursor(
      turnId: 't_1',
      deviceId: 'm_desktop',
      lastSeq: 41,
      sessionId: 's_1',
    );

    final service = buildService();
    await service.connect('m_desktop');
    await settle();

    // Nothing is sent before hello: frames written in `transportOpen` are
    // queued upstream with no subscriber and lost.
    expect(socket.sent, isEmpty);

    socket.emit(_hello());
    await settle();

    final subscribe = socket.sent.singleWhere(
      (frame) => frame.contains('"subscribe_turn"'),
    );
    // 41 is what the app had rendered; `after_seq` is exclusive, so the desktop
    // starts at 42. Sending 40 replays a line, 42 loses one.
    expect(subscribe, contains('"after_seq":41'));
    expect(subscribe, contains('"turn_id":"t_1"'));
    expect(subscribe, contains('"protocol_version":"2.0"'));
    // A resume must never be a `start_turn`: that would open a second turn and
    // the desktop would generate a new `turn_id`.
    expect(subscribe, isNot(contains('start_turn')));

    // The rest of the answer arrives from 42 and the cursor follows.
    socket.emit(_content(seq: 42, turnId: 't_1', text: '继续'));
    await settle();
    expect(service.messages.single.text, '继续');

    final cursor = await repository.loadCursor('t_1');
    expect(cursor?.lastSeq, 42);

    socket.emit(_content(seq: 43, turnId: 't_1', text: '说完'));
    socket.emit(_done(seq: 44, turnId: 't_1'));
    await settle();

    expect(service.messages.single.text, '继续说完');
    expect(service.messages.single.streaming, isFalse);
    // `done` clears the cursor so a later restart does not resurrect the turn.
    expect(await repository.loadCursor('t_1'), isNull);

    service.dispose();
  });

  test('a replayed event is not appended twice', () async {
    final service = buildService();
    await service.connect('m_desktop');
    await settle();
    socket.emit(_hello());
    await settle();

    socket.emit(_content(seq: 1, turnId: 't_2', text: '不'));
    await settle();
    // Same frame again: a duplicate delivery must not double the text.
    socket.emit(_content(seq: 1, turnId: 't_2', text: '不'));
    await settle();

    expect(service.messages.single.text, '不');

    socket.emit(_content(seq: 2, turnId: 't_2', text: '重复'));
    await settle();
    expect(service.messages.single.text, '不重复');

    service.dispose();
  });

  test('a turn that never finished is resumed, a finished one is not', () async {
    await repository.saveCursor(
      turnId: 't_3',
      deviceId: 'm_desktop',
      lastSeq: 7,
      sessionId: 's_1',
    );
    await repository.deleteCursor('t_3');

    final service = buildService();
    await service.connect('m_desktop');
    await settle();
    socket.emit(_hello());
    await settle();

    expect(
      socket.sent.where((frame) => frame.contains('subscribe_turn')),
      isEmpty,
    );

    service.dispose();
  });
}
