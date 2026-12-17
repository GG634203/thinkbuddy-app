import 'dart:async';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/features/remote/pages/remote_chat_page.dart';
import 'package:Kelivo/l10n/app_localizations_en.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stand-in for `/ws/phone`: counts how often the app closes it, so the
/// presence tolerance ("online:false keeps the socket open") is observable.
class _FakeRelaySocket implements RelaySocket {
  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();
  int closeCalls = 0;

  bool get isClosed => _closed.isCompleted;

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
    closeCalls++;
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

String _presence({required bool online, required int ts}) =>
    '{"type":"relay.presence","online":$online,"pod":"relay-test-1","ts":$ts}';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository repository;
  late List<_FakeRelaySocket> sockets;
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
      sockets.add(socket);
      return socket;
    },
  );

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = RemoteRepository(database);
    sockets = <_FakeRelaySocket>[];
    dialed = <String>[];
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

  test(
    'presence online:false greys the desktop without closing the socket',
    () async {
      final service = buildService();
      addTearDown(service.dispose);
      await service.connect('m_desktop');
      await settle();
      final socket = sockets.single;
      socket.emit(_hello());
      await settle();
      expect(service.state, RemoteConnState.ready);
      expect(service.desktopOnline, isTrue);

      socket.emit(_presence(online: false, ts: 0));
      await settle();

      expect(service.desktopOnline, isFalse);
      // `relay.presence{online:false}` moves ready -> draining; the socket stays.
      expect(service.state, RemoteConnState.draining);
      expect(socket.closeCalls, 0);
      expect(socket.isClosed, isFalse);
      expect(dialed, <String>['m_desktop']);
      final offlineRow = await repository.findDesktop('m_desktop');
      expect(offlineRow!.online, isFalse);
      expect(offlineRow.lastSeenAt, isNull);

      socket.emit(_presence(online: true, ts: 1700000000));
      await settle();

      expect(service.desktopOnline, isTrue);
      expect(service.state, RemoteConnState.ready);
      final onlineRow = await repository.findDesktop('m_desktop');
      expect(onlineRow!.online, isTrue);
      expect(
        onlineRow.lastSeenAt?.toUtc(),
        DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000, isUtc: true),
      );

      // A second offline blip keeps lastSeenAt and still does not close.
      socket.emit(_presence(online: false, ts: 0));
      await settle();
      final secondOffline = await repository.findDesktop('m_desktop');
      expect(secondOffline!.online, isFalse);
      expect(
        secondOffline.lastSeenAt?.toUtc(),
        DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000, isUtc: true),
      );
      expect(socket.closeCalls, 0);
      expect(dialed, <String>['m_desktop']);
    },
  );

  group('remoteChatBannerText', () {
    final l10n = AppLocalizationsEn();

    test('blocked outranks a revoked pairing and shows the blocked banner', () {
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: true,
          needsRepairing: true,
          state: RemoteConnState.blocked,
          desktopOnline: false,
          lastError: 'ignored',
        ),
        l10n.remoteStatusBlocked,
      );
    });

    test('a revoked pairing shows the repair prompt', () {
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: false,
          needsRepairing: true,
          state: RemoteConnState.idle,
          desktopOnline: false,
          lastError: 'ignored',
        ),
        l10n.remoteStatusRepair,
      );
    });

    test('ready with an offline desktop shows the offline banner', () {
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: false,
          needsRepairing: false,
          state: RemoteConnState.ready,
          desktopOnline: false,
          lastError: null,
        ),
        l10n.remoteDesktopOfflineBanner,
      );
    });

    test('ready with an online desktop shows no banner', () {
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: false,
          needsRepairing: false,
          state: RemoteConnState.ready,
          desktopOnline: true,
          lastError: null,
        ),
        isNull,
      );
    });

    test('draining is treated as connected-but-offline', () {
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: false,
          needsRepairing: false,
          state: RemoteConnState.draining,
          desktopOnline: false,
          lastError: null,
        ),
        l10n.remoteDesktopOfflineBanner,
      );
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: false,
          needsRepairing: false,
          state: RemoteConnState.draining,
          desktopOnline: true,
          lastError: null,
        ),
        isNull,
      );
    });

    test('other stop states keep their own error text', () {
      expect(
        remoteChatBannerText(
          l10n,
          isBlocked: false,
          needsRepairing: false,
          state: RemoteConnState.failed,
          desktopOnline: false,
          lastError: 'boom',
        ),
        'boom',
      );
    });
  });
}
