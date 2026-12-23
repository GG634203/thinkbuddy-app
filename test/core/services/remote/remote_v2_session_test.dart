import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_devices_api.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

/// Stand-in for `/ws/phone`: the test decides what arrives and what the phone
/// actually put on the wire.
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

/// A phone (own database + own fake socket) dialled against `m_a`.
class _Phone {
  _Phone(this.database, this.repository, this.service, this.socket);
  final AppDatabase database;
  final RemoteRepository repository;
  final RemoteSessionService service;
  final _FakeRelaySocket socket;

  static Future<_Phone> create({String deviceId = 'm_a'}) async {
    final database = AppDatabase(NativeDatabase.memory());
    final repository = RemoteRepository(database);
    await repository.upsertDesktop(
      deviceId: deviceId,
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
    final socket = _FakeRelaySocket();
    final service = RemoteSessionService(
      repository: repository,
      ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
      tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
      platformToken: () async => null,
      resolveTarget: (id) async => RelayTarget(
        socketUri: Uri.parse('wss://relay.test/ws/phone?d=$id'),
        accessToken: 'access-token',
      ),
      connector: (uri, {headers = const {}, protocols = const []}) async =>
          socket,
    );
    return _Phone(database, repository, service, socket);
  }

  static Future<_Phone> ready({
    String deviceId = 'm_a',
    ({String turnId, int lastSeq, String sessionId})? cursor,
  }) async {
    final phone = await create(deviceId: deviceId);
    if (cursor != null) {
      await phone.repository.saveCursor(
        turnId: cursor.turnId,
        deviceId: deviceId,
        lastSeq: cursor.lastSeq,
        sessionId: cursor.sessionId,
      );
    }
    await phone.service.connect(deviceId);
    await settle();
    phone.socket.emit(_hello());
    await settle();
    expect(phone.service.state, RemoteConnState.ready);
    return phone;
  }

  Future<void> dispose() async {
    service.dispose();
    await database.close();
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('4004 remote disabled', () {
    late AppDatabase database;
    late RemoteRepository repository;
    late Map<String, _FakeRelaySocket> sockets;
    late List<String> dialed;

    RemoteSessionService buildService({
      RemoteDevicesApi? devicesApi,
    }) => RemoteSessionService(
      repository: repository,
      ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
      tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
      platformToken: () async => null,
      devicesApi: devicesApi,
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
        name: '书房电脑',
        platform: 'windows',
        pairedAt: DateTime(2026, 1, 1),
      );
      await repository.upsertDesktop(
        deviceId: 'm_b',
        name: '办公室电脑',
        platform: 'windows',
        pairedAt: DateTime(2026, 1, 2),
      );
    });

    tearDown(() async {
      await database.close();
    });

    test(
      '4004 settles on idle with isRemoteDisabled and connect does not redial',
      () async {
        final service = buildService();
        addTearDown(service.dispose);
        await service.connect('m_a');
        await settle();
        sockets['m_a']!.emit(_hello());
        await settle();
        expect(service.state, RemoteConnState.ready);

        sockets['m_a']!.serverClose(4004, 'remote_disabled');
        await settle();

        expect(service.state, RemoteConnState.idle);
        expect(service.isRemoteDisabled, isTrue);
        expect(service.needsReconnect, isTrue);
        expect(service.needsRepairing, isFalse);
        expect(service.lastError, RemoteSessionService.remoteDisabledMessage);
        expect(dialed, <String>['m_a']);
        // The pair row stays: switching the switch back on needs no re-pair.
        expect(
          (await repository.listDesktops()).map((d) => d.deviceId),
          contains('m_a'),
        );

        await service.connect('m_a');
        await settle();
        expect(dialed, <String>['m_a']);
        expect(service.state, RemoteConnState.idle);
        expect(service.lastError, RemoteSessionService.remoteDisabledMessage);
      },
    );

    test(
      'relay.error remote_disabled marks the session disabled without a close',
      () async {
        final service = buildService();
        addTearDown(service.dispose);
        await service.connect('m_a');
        await settle();
        sockets['m_a']!.emit(_hello());
        await settle();

        sockets['m_a']!.emit(
          '{"type":"relay.error","code":"remote_disabled"}',
        );
        await settle();

        expect(service.isRemoteDisabled, isTrue);
        expect(service.state, RemoteConnState.idle);
        expect(service.lastError, RemoteSessionService.remoteDisabledMessage);

        await service.connect('m_a');
        await settle();
        expect(dialed, <String>['m_a']);
      },
    );

    test('switching to another desktop clears 4004 and dials', () async {
      final service = buildService();
      addTearDown(service.dispose);
      await service.connect('m_a');
      await settle();
      sockets['m_a']!.emit(_hello());
      await settle();
      sockets['m_a']!.serverClose(4004, 'remote_disabled');
      await settle();
      expect(service.isRemoteDisabled, isTrue);

      await service.switchDevice('m_b');
      await settle();

      expect(service.isRemoteDisabled, isFalse);
      expect(service.lastError, isNull);
      expect(dialed, <String>['m_a', 'm_b']);
      sockets['m_b']!.emit(_hello());
      await settle();
      expect(service.state, RemoteConnState.ready);
    });

    test(
      'retryConnection clears 4004 when the refreshed snapshot reports the switch on',
      () async {
        var remoteEnabled = false;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          final path = request.uri.path;
          if (path == '/relay/token') {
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
          if (path == '/relay/devices') {
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode(<String, Object?>{
                'devices': <Map<String, Object?>>[
                  <String, Object?>{
                    'device_id': 'm_a',
                    'name': '书房电脑',
                    'platform': 'windows',
                    'online': true,
                    'pod': 'relay-p1',
                    'created_at': '2026-01-01T00:00:00Z',
                    'remote_enabled': remoteEnabled,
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

        final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
        final tokens = RelayTokenClient(baseUri: baseUri);
        addTearDown(tokens.close);
        final api = RemoteDevicesApi(
          tokens: tokens,
          store: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
          uuid: const Uuid(),
          platformToken: () async => 'pt-1',
        );
        addTearDown(api.close);

        final service = buildService(devicesApi: api);
        addTearDown(service.dispose);
        await service.connect('m_a');
        await settle();
        sockets['m_a']!.emit(_hello());
        await settle();
        sockets['m_a']!.serverClose(4004, 'remote_disabled');
        await settle();
        expect(service.isRemoteDisabled, isTrue);

        // Still off: the refresh keeps the message and does not dial.
        await service.retryConnection();
        await settle();
        expect(service.isRemoteDisabled, isTrue);
        expect(service.lastError, RemoteSessionService.remoteDisabledMessage);
        expect(dialed, <String>['m_a']);

        // Switched back on: retry clears the flag and dials again.
        remoteEnabled = true;
        await service.retryConnection();
        await settle();
        expect(service.isRemoteDisabled, isFalse);
        expect(service.lastError, isNull);
        expect(dialed, <String>['m_a', 'm_a']);
        sockets['m_a']!.emit(_hello());
        await settle();
        expect(service.state, RemoteConnState.ready);
      },
    );
  });

  group('multi-phone ownership gate', () {
    test(
      'a phone drops a broadcast turn claimed by another submission and renders its own',
      () async {
        final phoneA = await _Phone.ready();
        addTearDown(phoneA.dispose);
        final phoneB = await _Phone.ready();
        addTearDown(phoneB.dispose);

        await phoneA.service.send('A 的消息');
        await settle();
        final cidA = _submissionIdOf(phoneA.socket.sent.last);
        expect(cidA, isNotNull);
        await phoneB.service.send('B 的消息');
        await settle();
        final cidB = _submissionIdOf(phoneB.socket.sent.last);
        expect(cidB, isNotNull);
        expect(cidB, isNot(cidA));

        // Desktop starts A's turn: only phone A may render it.
        phoneA.socket.emit(
          _eventFrame(
            seq: 1,
            type: 'session',
            turnId: 't_A',
            metadata: <String, Object?>{'client_submission_id': cidA},
          ),
        );
        phoneB.socket.emit(
          _eventFrame(
            seq: 1,
            type: 'session',
            turnId: 't_A',
            metadata: <String, Object?>{'client_submission_id': cidA},
          ),
        );
        await settle();
        phoneA.socket.emit(
          _eventFrame(seq: 2, type: 'content', turnId: 't_A', content: 'A 的回复'),
        );
        phoneB.socket.emit(
          _eventFrame(seq: 2, type: 'content', turnId: 't_A', content: 'A 的回复'),
        );
        await settle();

        expect(
          phoneA.service.messages.any((m) => !m.fromUser && m.text.contains('A 的回复')),
          isTrue,
        );
        expect(
          phoneB.service.messages.any((m) => m.text.contains('A 的回复')),
          isFalse,
        );

        // B's own turn still renders on B.
        phoneB.socket.emit(
          _eventFrame(
            seq: 1,
            type: 'session',
            turnId: 't_B',
            metadata: <String, Object?>{'client_submission_id': cidB},
          ),
        );
        await settle();
        phoneB.socket.emit(
          _eventFrame(seq: 2, type: 'content', turnId: 't_B', content: 'B 的回复'),
        );
        await settle();

        expect(
          phoneB.service.messages.any((m) => !m.fromUser && m.text.contains('B 的回复')),
          isTrue,
        );
        expect(
          phoneA.service.messages.any((m) => m.text.contains('B 的回复')),
          isFalse,
        );
      },
    );

    test(
      'an old desktop without client_submission_id degrades to full broadcast rendering',
      () async {
        final phone = await _Phone.ready();
        addTearDown(phone.dispose);
        await phone.service.send('你好');
        await settle();

        phone.socket.emit(
          _eventFrame(seq: 1, type: 'session', turnId: 't_legacy'),
        );
        await settle();
        phone.socket.emit(
          _eventFrame(
            seq: 2,
            type: 'content',
            turnId: 't_legacy',
            content: '老电脑的回复',
          ),
        );
        await settle();

        expect(
          phone.service.messages.any(
            (m) => !m.fromUser && m.text.contains('老电脑的回复'),
          ),
          isTrue,
        );
      },
    );

    test(
      'a foreign protocol_error is dropped while the echoed one is shown once',
      () async {
        final phone = await _Phone.ready();
        addTearDown(phone.dispose);

        // No pending submission: even an empty echo is dropped.
        phone.socket.emit(
          jsonEncode(<String, Object?>{
            'type': 'protocol_error',
            'error_code': 'invalid_frame',
            'message': '不该出现的错误',
          }),
        );
        await settle();
        expect(phone.service.messages, isEmpty);

        // Foreign submission id: dropped, nothing added.
        phone.socket.emit(
          jsonEncode(<String, Object?>{
            'type': 'protocol_error',
            'error_code': 'invalid_frame',
            'message': '别人的错误',
            'client_submission_id': 'foreign-submission',
          }),
        );
        await settle();
        expect(phone.service.messages, isEmpty);

        await phone.service.send('你好');
        await settle();
        final cid = _submissionIdOf(phone.socket.sent.last);
        expect(cid, isNotNull);

        phone.socket.emit(
          jsonEncode(<String, Object?>{
            'type': 'protocol_error',
            'error_code': 'invalid_frame',
            'message': '我的帧有问题',
            'client_submission_id': cid,
          }),
        );
        await settle();

        expect(phone.service.messages.where((m) => m.isError), hasLength(1));
        expect(
          phone.service.messages.singleWhere((m) => m.isError).text,
          '我的帧有问题',
        );

        // The pending submission was cleared by the terminal protocol error, so
        // a second empty-echo error is dropped.
        phone.socket.emit(
          jsonEncode(<String, Object?>{
            'type': 'protocol_error',
            'error_code': 'invalid_frame',
            'message': '重复的错误',
          }),
        );
        await settle();
        expect(phone.service.messages.where((m) => m.isError), hasLength(1));
      },
    );

    test(
      'a resumed turn is claimed from the local cursor even without client_submission_id',
      () async {
        final phone = await _Phone.ready(
          cursor: (turnId: 't_old', lastSeq: 2, sessionId: 's_old'),
        );
        addTearDown(phone.dispose);

        // The stored cursor was sent as subscribe_turn(after_seq=2).
        expect(
          phone.socket.sent.any(
            (frame) =>
                frame.contains('"type":"subscribe_turn"') &&
                frame.contains('"after_seq":2') &&
                frame.contains('"turn_id":"t_old"'),
          ),
          isTrue,
        );

        phone.socket.emit(
          _eventFrame(
            seq: 3,
            type: 'content',
            turnId: 't_old',
            content: '续传的回复',
          ),
        );
        await settle();
        expect(
          phone.service.messages.any(
            (m) => !m.fromUser && m.text.contains('续传的回复'),
          ),
          isTrue,
        );

        // A foreign turn without client_submission_id is still dropped.
        phone.socket.emit(
          _eventFrame(
            seq: 3,
            type: 'content',
            turnId: 't_foreign',
            content: '陌生回合',
          ),
        );
        await settle();
        expect(
          phone.service.messages.any((m) => m.text.contains('陌生回合')),
          isFalse,
        );
      },
    );
  });
}
