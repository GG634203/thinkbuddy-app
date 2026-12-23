import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_devices_api.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

typedef _DeviceJson = Map<String, Object?>;

/// One phone with a local Drift database and a real `RemoteDevicesApi` pointed
/// at a loopback HTTP server serving `GET /relay/devices`. No websocket is
/// dialled — these tests only exercise [RemoteSessionService.refreshDevices].
class _Harness {
  _Harness(
    this.database,
    this.repository,
    this.service,
    this.server,
    this.api,
    this.tokens,
  );

  final AppDatabase database;
  final RemoteRepository repository;
  final RemoteSessionService service;
  final HttpServer server;
  final RemoteDevicesApi api;
  final RelayTokenClient tokens;

  List<_DeviceJson> devices = <_DeviceJson>[];

  Future<void> dispose() async {
    service.dispose();
    api.close();
    tokens.close();
    await server.close(force: true);
    await database.close();
  }
}

Future<_Harness> _createHarness() async {
  final database = AppDatabase(NativeDatabase.memory());
  final repository = RemoteRepository(database);
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  late _Harness harness;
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
        jsonEncode(<String, Object?>{'devices': harness.devices}),
      );
      await request.response.close();
      return;
    }
    request.response.statusCode = 404;
    await request.response.close();
  });

  final baseUri = Uri.parse('http://127.0.0.1:${server.port}');
  final tokens = RelayTokenClient(baseUri: baseUri);
  final api = RemoteDevicesApi(
    tokens: tokens,
    store: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    uuid: const Uuid(),
    platformToken: () async => 'pt-1',
  );
  final service = RemoteSessionService(
    repository: repository,
    ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    tokenClient: tokens,
    platformToken: () async => null,
    devicesApi: api,
    resolveTarget: (id) async => RelayTarget(
      socketUri: Uri.parse('wss://relay.test/ws/phone?d=$id'),
      accessToken: 'access-token',
    ),
    connector: (uri, {headers = const {}, protocols = const []}) async =>
        throw StateError('this test never dials'),
  );
  harness = _Harness(database, repository, service, server, api, tokens);
  return harness;
}

_DeviceJson _dev({
  required String id,
  required String name,
  required String platform,
  bool online = false,
  String? created,
  String? lastSeen,
  bool remoteEnabled = true,
}) => <String, Object?>{
  'device_id': id,
  'name': name,
  'platform': platform,
  'online': online,
  if (online) 'pod': 'relay-test-1',
  'created_at': created,
  'remote_enabled': remoteEnabled,
  'last_seen_at': lastSeen,
};

Future<void> _pair(_Harness h, String id, String name, String platform) =>
    h.repository.upsertDesktop(
      deviceId: id,
      name: name,
      platform: platform,
      pairedAt: DateTime.utc(2025, 12, 22),
    );

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'same-name same-platform rows fold to the online one and drop the stale local row',
    () async {
      final h = await _createHarness();
      addTearDown(h.dispose);
      await _pair(h, 'm_old', 'WIN-8K2L35G3H1E', 'windows');
      await _pair(h, 'm_new', 'WIN-8K2L35G3H1E', 'windows');
      h.devices = <_DeviceJson>[
        _dev(
          id: 'm_old',
          name: 'WIN-8K2L35G3H1E',
          platform: 'windows',
          created: '2025-12-21T15:47:45Z',
        ),
        _dev(
          id: 'm_new',
          name: 'WIN-8K2L35G3H1E',
          platform: 'windows',
          online: true,
          created: '2025-12-22T15:17:18Z',
          lastSeen: '2026-01-01T00:00:00Z',
        ),
      ];

      await h.service.refreshDevices();

      expect(h.service.discovered.map((d) => d.deviceId), <String>['m_new']);
      expect(
        (await h.repository.listDesktops()).map((d) => d.deviceId),
        <String>['m_new'],
      );
      expect((await h.repository.findDesktop('m_new'))!.online, isTrue);
      expect(await h.repository.findDesktop('m_old'), isNull);
    },
  );

  test(
    'local row of an old identity is removed when the snapshot has a same-identity replacement',
    () async {
      final h = await _createHarness();
      addTearDown(h.dispose);
      await _pair(h, 'm_old', 'WIN-8K2L35G3H1E', 'windows');
      h.devices = <_DeviceJson>[
        _dev(
          id: 'm_new',
          name: 'WIN-8K2L35G3H1E',
          platform: 'windows',
          online: true,
          created: '2025-12-22T15:17:18Z',
        ),
      ];

      await h.service.refreshDevices();

      expect(h.service.discovered.map((d) => d.deviceId), <String>['m_new']);
      expect(await h.repository.listDesktops(), isEmpty);
    },
  );

  test(
    'local row whose identity survives locally is kept when the snapshot has only the online identity',
    () async {
      final h = await _createHarness();
      addTearDown(h.dispose);
      await _pair(h, 'm_old', 'WIN-8K2L35G3H1E', 'windows');
      h.devices = <_DeviceJson>[
        _dev(
          id: 'm_old',
          name: 'WIN-8K2L35G3H1E',
          platform: 'windows',
          created: '2025-12-21T15:47:45Z',
        ),
        _dev(
          id: 'm_new',
          name: 'WIN-8K2L35G3H1E',
          platform: 'windows',
          online: true,
          created: '2025-12-22T15:17:18Z',
        ),
      ];

      await h.service.refreshDevices();

      expect(h.service.discovered.map((d) => d.deviceId), <String>['m_new']);
      expect(await h.repository.listDesktops(), isEmpty);
    },
  );

  test(
    'a local row missing from the snapshot without a same-identity replacement stays; snapshot-only rows are never inserted',
    () async {
      final h = await _createHarness();
      addTearDown(h.dispose);
      await _pair(h, 'm_desktop', '书房电脑', 'windows');
      await _pair(h, 'm_second', '第二台', 'macos');
      h.devices = <_DeviceJson>[
        _dev(
          id: 'm_desktop',
          name: '书房电脑',
          platform: 'windows',
          online: true,
        ),
        _dev(
          id: 'm_ghost',
          name: '另一台电脑',
          platform: 'windows',
          online: true,
        ),
      ];

      await h.service.refreshDevices();

      expect(
        (await h.repository.listDesktops()).map((d) => d.deviceId).toSet(),
        <String>{'m_desktop', 'm_second'},
      );
      expect((await h.repository.findDesktop('m_desktop'))!.online, isTrue);
      expect((await h.repository.findDesktop('m_second'))!.online, isFalse);
      expect(await h.repository.findDesktop('m_ghost'), isNull);
      expect(
        h.service.discovered.map((d) => d.deviceId).toSet(),
        <String>{'m_desktop', 'm_ghost'},
      );
    },
  );

  test('online wins over a newer createdAt', () async {
    final h = await _createHarness();
    addTearDown(h.dispose);
    await _pair(h, 'm_a', '书房电脑', 'windows');
    await _pair(h, 'm_b', '书房电脑', 'windows');
    h.devices = <_DeviceJson>[
      _dev(
        id: 'm_a',
        name: '书房电脑',
        platform: 'windows',
        online: true,
        created: '2025-01-01T00:00:00Z',
      ),
      _dev(
        id: 'm_b',
        name: '书房电脑',
        platform: 'windows',
        created: '2026-06-01T00:00:00Z',
      ),
    ];

    await h.service.refreshDevices();

    expect(h.service.discovered.map((d) => d.deviceId), <String>['m_a']);
    expect(
      (await h.repository.listDesktops()).map((d) => d.deviceId),
      <String>['m_a'],
    );
  });

  test('both offline: newest lastSeenAt wins, then newest createdAt', () async {
    final h = await _createHarness();
    addTearDown(h.dispose);
    h.devices = <_DeviceJson>[
      _dev(
        id: 'm_a',
        name: '书房电脑',
        platform: 'windows',
        created: '2025-01-01T00:00:00Z',
        lastSeen: '2026-01-01T00:00:00Z',
      ),
      _dev(
        id: 'm_b',
        name: '书房电脑',
        platform: 'windows',
        created: '2025-02-01T00:00:00Z',
        lastSeen: '2026-01-02T00:00:00Z',
      ),
      _dev(
        id: 'm_c',
        name: '办公室电脑',
        platform: 'windows',
        created: '2025-04-01T00:00:00Z',
      ),
      _dev(
        id: 'm_d',
        name: '办公室电脑',
        platform: 'windows',
        created: '2025-05-01T00:00:00Z',
      ),
    ];

    await h.service.refreshDevices();

    expect(
      h.service.discovered.map((d) => d.deviceId).toSet(),
      <String>{'m_b', 'm_d'},
    );
  });

  test('empty name or platform never folds rows together', () async {
    final h = await _createHarness();
    addTearDown(h.dispose);
    h.devices = <_DeviceJson>[
      _dev(id: 'm_1', name: '', platform: ''),
      _dev(id: 'm_2', name: '', platform: ''),
      _dev(id: 'm_3', name: '书房电脑', platform: ''),
      _dev(id: 'm_4', name: '书房电脑', platform: ''),
      _dev(id: 'm_5', name: '', platform: 'windows'),
      _dev(id: 'm_6', name: '', platform: 'windows'),
    ];

    await h.service.refreshDevices();

    expect(
      h.service.discovered.map((d) => d.deviceId).toSet(),
      <String>{'m_1', 'm_2', 'm_3', 'm_4', 'm_5', 'm_6'},
    );
  });

  test('a request failure keeps the local rows intact', () async {
    final h = await _createHarness();
    addTearDown(h.dispose);
    await _pair(h, 'm_old', 'WIN-8K2L35G3H1E', 'windows');
    // Make the devices endpoint blow up after the snapshot was loaded.
    h.devices = <_DeviceJson>[];
    await h.server.close(force: true);

    await h.service.refreshDevices();

    expect(
      h.service.devicesAvailability,
      RemoteDevicesAvailability.unavailable,
    );
    expect(
      (await h.repository.listDesktops()).map((d) => d.deviceId),
      <String>['m_old'],
    );
  });
}
