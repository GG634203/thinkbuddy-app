import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/features/remote/controllers/remote_controller.dart';
import 'package:Kelivo/features/remote/remote_conversation_store.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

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
    if (!_messages.isClosed) unawaited(_messages.close());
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

Future<void> settle([int rounds = 40]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String _hello() =>
    '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1",'
    '"server_time":1767579244}';

String _eventFrame({
  required int seq,
  required String type,
  required String turnId,
  String content = '',
  Map<String, Object?> metadata = const <String, Object?>{},
}) => jsonEncode(<String, Object?>{
  'type': type,
  'seq': seq,
  'turn_id': turnId,
  'session_id': 's_1',
  if (content.isNotEmpty) 'content': content,
  'timestamp': 1767579244.812,
  'metadata': metadata,
  'protocol_version': '2.0',
});

String? _submissionIdOf(String frame) {
  final decoded = jsonDecode(frame);
  if (decoded is! Map<String, Object?>) return null;
  if (decoded['type'] != 'start_turn') return null;
  final id = decoded['client_submission_id'];
  return id is String && id.isNotEmpty ? id : null;
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository remoteRepository;
  late ChatDatabaseRepository chatRepository;
  late RemoteConversationStore store;
  late List<_FakeRelaySocket> sockets;
  late List<String> dialed;

  RemoteSessionService buildSession({
    RelayTokenClient? tokenClient,
    Future<String?> Function()? platformToken,
  }) => RemoteSessionService(
    repository: remoteRepository,
    ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    tokenClient:
        tokenClient ??
        RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
    platformToken: platformToken ?? () async => null,
    resolveTarget: (deviceId) async => RelayTarget(
      socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
      accessToken: 'access-token',
    ),
    connector: (uri, {headers = const {}, protocols = const []}) async {
      dialed.add(uri.queryParameters['d']!);
      final socket = _FakeRelaySocket();
      sockets.add(socket);
      return socket;
    },
  );

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    remoteRepository = RemoteRepository(database);
    chatRepository = ChatDatabaseRepository(database);
    await chatRepository.ensureReady();
    store = RemoteConversationStore(repository: chatRepository);
    sockets = <_FakeRelaySocket>[];
    dialed = <String>[];
    await remoteRepository.upsertDesktop(
      deviceId: 'm_a',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
    await remoteRepository.upsertDesktop(
      deviceId: 'm_b',
      name: '办公室电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 2),
    );
  });

  tearDown(() async {
    await chatRepository.close();
  });

  test(
    'switchTo creates a conversation with the system notice, binds it and dials; '
    'switching again starts a fresh empty conversation',
    () async {
      final session = buildSession();
      addTearDown(session.dispose);
      final controller = RemoteController(
        session: session,
        repository: remoteRepository,
        conversations: store,
      );
      addTearDown(controller.dispose);
      controller.start();
      await settle();

      final first = await controller.switchTo('m_a');
      await settle();
      expect(first, isNotNull);
      expect(controller.activeConversationId, first);
      expect(dialed, <String>['m_a']);
      final firstRow = await store.getConversation(first!);
      expect(firstRow!.title, '与 书房电脑 的对话');
      expect(RemoteConversationStore.deviceIdOf(firstRow), 'm_a');

      sockets.last.emit(_hello());
      await settle();
      expect(session.state, RemoteConnState.ready);

      final second = await controller.switchTo('m_a');
      await settle();
      expect(second, isNotNull);
      expect(second, isNot(first));
      expect(controller.activeConversationId, second);
      // The new conversation starts empty even though the same desktop stays
      // connected.
      expect(session.messages, isEmpty);

      final transcripts = await store.loadTranscript(first);
      expect(transcripts.map((m) => m.text), <String>['已切换到电脑 书房电脑']);
      final secondTranscript = await store.loadTranscript(second!);
      expect(secondTranscript.map((m) => m.text), <String>['已切换到电脑 书房电脑']);
      final all = await chatRepository.getAllConversations();
      expect(
        all.where(RemoteConversationStore.isRemoteConversation).map((c) => c.id),
        containsAll(<String>[first, second]),
      );
    },
  );

  test(
    'send/done persist the transcript locally; reopening restores it and '
    'continues the desktop session id',
    () async {
      final session = buildSession();
      addTearDown(session.dispose);
      final controller = RemoteController(
        session: session,
        repository: remoteRepository,
        conversations: store,
      );
      addTearDown(controller.dispose);
      controller.start();
      await settle();

      final conversationId = (await controller.switchTo('m_a'))!;
      await settle();
      sockets.last.emit(_hello());
      await settle();

      expect(await controller.send('你好'), isTrue);
      await settle();
      final cid = _submissionIdOf(sockets.last.sent.last);
      expect(cid, isNotNull);
      final sentStart = jsonDecode(sockets.last.sent.last) as Map<String, dynamic>;
      expect(sentStart['session_id'], isNull);

      sockets.last.emit(
        _eventFrame(
          seq: 1,
          type: 'session',
          turnId: 't_1',
          metadata: <String, Object?>{'client_submission_id': cid},
        ),
      );
      await settle();
      sockets.last.emit(
        _eventFrame(seq: 2, type: 'content', turnId: 't_1', content: '回答内容'),
      );
      await settle();
      sockets.last.emit(
        _eventFrame(
          seq: 3,
          type: 'done',
          turnId: 't_1',
          metadata: <String, Object?>{'status': 'completed'},
        ),
      );
      await settle();

      var transcript = await store.loadTranscript(conversationId);
      expect(transcript.map((m) => m.text).toList(), <String>[
        '已切换到电脑 书房电脑',
        '你好',
        '回答内容',
      ]);
      expect(transcript[1].fromUser, isTrue);
      expect(transcript[2].fromUser, isFalse);
      var row = await store.getConversation(conversationId);
      expect(row!.extras[RemoteConversationStore.sessionIdKey], 's_1');
      expect(row.extras.containsKey(RemoteConversationStore.turnIdKey), isFalse);
      // The first user message promoted the placeholder title.
      expect(row.title, '你好');

      await controller.leaveConversation(conversationId: conversationId);
      await settle();
      expect(controller.activeConversationId, isNull);
      expect(session.state, RemoteConnState.idle);

      expect(await controller.openConversation(conversationId), isTrue);
      await settle();
      expect(controller.activeConversationId, conversationId);
      expect(session.messages.map((m) => m.text).toList(), <String>[
        '已切换到电脑 书房电脑',
        '你好',
        '回答内容',
      ]);
      expect(session.messages.first.isSystem, isTrue);

      // A new socket was dialled; after hello the next send continues s_1.
      expect(sockets, hasLength(2));
      sockets.last.emit(_hello());
      await settle();
      expect(await controller.send('继续'), isTrue);
      await settle();
      final nextStart = jsonDecode(sockets.last.sent.last) as Map<String, dynamic>;
      expect(nextStart['type'], 'start_turn');
      expect(nextStart['session_id'], 's_1');
      expect(nextStart['content'], '继续');

      transcript = await store.loadTranscript(conversationId);
      expect(transcript.last.text, '继续');
    },
  );

  test(
    'leaveConversation ignores a stale conversation id but leaves the active one',
    () async {
      final session = buildSession();
      addTearDown(session.dispose);
      final controller = RemoteController(
        session: session,
        repository: remoteRepository,
        conversations: store,
      );
      addTearDown(controller.dispose);
      controller.start();
      await settle();

      final first = (await controller.switchTo('m_a'))!;
      await settle();
      sockets.last.emit(_hello());
      await settle();
      final second = (await controller.switchTo('m_a'))!;
      await settle();
      expect(controller.activeConversationId, second);
      expect(session.state, RemoteConnState.ready);

      // The replaced page's dispose arrives late: must not tear down `second`.
      await controller.leaveConversation(conversationId: first);
      await settle();
      expect(controller.activeConversationId, second);
      expect(session.state, RemoteConnState.ready);

      await controller.leaveConversation(conversationId: second);
      await settle();
      expect(controller.activeConversationId, isNull);
      expect(session.state, RemoteConnState.idle);
    },
  );

  test('openConversation rejects unknown and local conversations', () async {
    final session = buildSession();
    addTearDown(session.dispose);
    final controller = RemoteController(
      session: session,
      repository: remoteRepository,
      conversations: store,
    );
    addTearDown(controller.dispose);

    expect(await controller.openConversation('missing'), isFalse);

    await chatRepository.putConversation(
      Conversation(id: 'local-1', title: '本机对话'),
    );
    expect(await controller.openConversation('local-1'), isFalse);
    expect(controller.activeConversationId, isNull);
  });

  test('connectToDevice maps 403 remote_disabled onto connectError and clears it', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path == '/relay/token') {
        final raw = await utf8.decoder.bind(request).join();
        final body = raw.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(raw) as Map<String, dynamic>;
        final deviceId = body['device_id'] is String
            ? body['device_id'] as String
            : '';
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode(<String, Object?>{
            'access_token': 'access-$deviceId',
            'refresh_token': 'refresh-$deviceId',
            'expires_in': 300,
            'refresh_expires_in': 86400,
            'device_id': deviceId,
            'role': 'phone',
            'account_id': 'acct-1',
          }),
        );
        await request.response.close();
        return;
      }
      request.response.statusCode = 403;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode(<String, Object?>{
          'code': 'remote_disabled',
          'message': 'remote connections are off',
        }),
      );
      await request.response.close();
    });

    final tokens = RelayTokenClient(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
    );
    addTearDown(tokens.close);
    final session = buildSession(
      tokenClient: tokens,
      platformToken: () async => 'pt-1',
    );
    addTearDown(session.dispose);
    final controller = RemoteController(
      session: session,
      repository: remoteRepository,
      conversations: store,
    );
    addTearDown(controller.dispose);
    controller.start();
    await settle();

    final result = await controller.connectToDevice('m_a', phoneLabel: '我的手机');
    expect(result, isNull);
    expect(controller.connecting, isFalse);
    expect(controller.connectError, RemoteSessionService.remoteDisabledMessage);

    controller.clearConnectError();
    expect(controller.connectError, isNull);
  });
}
