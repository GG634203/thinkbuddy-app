import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/models/relay_ticket.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/core/services/remote/secure_relay_store.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// In-memory [SecureKeyValue] that can simulate a wiped Keystore (empty map)
/// or a failing read/write.
class _MemorySecureKeyValue implements SecureKeyValue {
  final Map<String, String> values = <String, String>{};
  bool failReads = false;
  bool failWrites = false;

  @override
  Future<String?> read(String key) async {
    if (failReads) throw StateError('secure_read_failed');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrites) throw StateError('secure_write_failed');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

RelayTicket _ticket({
  String deviceId = 'm_dev',
  String accessToken = 'legacy-access',
}) => RelayTicket(
  deviceId: deviceId,
  role: 'phone',
  accessToken: accessToken,
  refreshToken: 'refresh-token',
  accessExpiresAt: DateTime.now().add(const Duration(minutes: 5)),
  refreshExpiresAt: DateTime.now().add(const Duration(days: 90)),
  accountId: 'acct-1',
);

Future<void> settle([int rounds = 30]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const String _ticketKey = 'remote_relay_ticket_v1:m_dev:phone';
const String _phoneIdKey = 'remote_phone_device_id_v1';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  test(
    'a legacy plaintext ticket migrates to secure storage on warmUp',
    () async {
      final legacy = InMemoryRelayKeyValueStore();
      final ticket = _ticket();
      legacy.values[_ticketKey] = jsonEncode(ticket.toJson());
      final secure = _MemorySecureKeyValue();
      // No explicit `legacy:` — the ticket store defaults it to `store`.
      final store = RemoteTicketStore(
        store: legacy,
        secureTickets: SecureRelayStore(secure: secure),
      );

      await store.warmUp('m_dev');

      expect(secure.values[_ticketKey], jsonEncode(ticket.toJson()));
      expect(legacy.values.containsKey(_ticketKey), isFalse);
      final loaded = store.load('m_dev');
      expect(loaded, isNotNull);
      expect(loaded!.deviceId, 'm_dev');
      expect(loaded.accessToken, 'legacy-access');
    },
  );

  test('a secure value already present wins over the legacy copy', () async {
    final legacy = InMemoryRelayKeyValueStore();
    legacy.values[_ticketKey] = jsonEncode(_ticket(accessToken: 'old'));
    final secure = _MemorySecureKeyValue();
    final fresh = _ticket(accessToken: 'fresh');
    secure.values[_ticketKey] = jsonEncode(fresh.toJson());
    final store = RemoteTicketStore(
      store: legacy,
      secureTickets: SecureRelayStore(secure: secure, legacy: legacy),
    );

    await store.warmUp('m_dev');

    expect(store.load('m_dev')?.accessToken, 'fresh');
    expect(legacy.values.containsKey(_ticketKey), isFalse);
  });

  test('a failing secure write keeps the ticket usable in memory', () async {
    final legacy = InMemoryRelayKeyValueStore();
    final secure = _MemorySecureKeyValue()..failWrites = true;
    final store = RemoteTicketStore(
      store: legacy,
      secureTickets: SecureRelayStore(secure: secure),
    );

    await store.save(_ticket(accessToken: 'fresh-access'));

    expect(secure.values, isEmpty);
    final loaded = store.load('m_dev');
    expect(loaded, isNotNull);
    expect(loaded!.accessToken, 'fresh-access');
  });

  test(
    'a failed migration write keeps the legacy copy and still loads it',
    () async {
      final legacy = InMemoryRelayKeyValueStore();
      final ticket = _ticket(accessToken: 'legacy-access');
      legacy.values[_ticketKey] = jsonEncode(ticket.toJson());
      final secure = _MemorySecureKeyValue()..failWrites = true;
      final store = RemoteTicketStore(
        store: legacy,
        secureTickets: SecureRelayStore(secure: secure),
      );

      await store.warmUp('m_dev');

      expect(legacy.values.containsKey(_ticketKey), isTrue);
      expect(secure.values.containsKey(_ticketKey), isFalse);
      expect(store.load('m_dev')?.accessToken, 'legacy-access');
    },
  );

  test('a failing secure read leaves warmUp silent and load null', () async {
    final legacy = InMemoryRelayKeyValueStore();
    final secure = _MemorySecureKeyValue()..failReads = true;
    final store = RemoteTicketStore(
      store: legacy,
      secureTickets: SecureRelayStore(secure: secure),
    );

    await store.warmUp('m_dev');

    expect(store.load('m_dev'), isNull);
  });

  test(
    'phoneDeviceId stays in plaintext prefs across a wiped Keystore',
    () async {
      final legacy = InMemoryRelayKeyValueStore();
      final secure = _MemorySecureKeyValue();
      final first = RemoteTicketStore(
        store: legacy,
        secureTickets: SecureRelayStore(secure: secure),
      );
      final phoneId = await first.phoneDeviceId();
      expect(phoneId, isNotEmpty);
      expect(legacy.values[_phoneIdKey], phoneId);
      expect(secure.values.containsKey(_phoneIdKey), isFalse);

      // Keystore wiped; prefs survive.
      secure.values.clear();
      final second = RemoteTicketStore(
        store: legacy,
        secureTickets: SecureRelayStore(secure: secure),
      );
      expect(await second.phoneDeviceId(), phoneId);
    },
  );

  test('a 403 pairing_revoked exchange settles on idle with needsRepairing, '
      'no dial and no retry loop', () async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final repository = RemoteRepository(database);
    await repository.upsertDesktop(
      deviceId: 'm_dev',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );

    var requests = 0;
    final tokenClient = RelayTokenClient(
      baseUri: Uri.parse('https://relay.test'),
      httpClient: MockClient((request) async {
        requests++;
        return http.Response(
          '{"code":"pairing_revoked","message":"pairing revoked"}',
          403,
          headers: const {'content-type': 'application/json'},
        );
      }),
      delay: (_) async {},
    );
    var dialed = 0;
    final service = RemoteSessionService(
      repository: repository,
      ticketStore: RemoteTicketStore(
        store: InMemoryRelayKeyValueStore(),
        secureTickets: SecureRelayStore(secure: _MemorySecureKeyValue()),
      ),
      tokenClient: tokenClient,
      platformToken: () async => 'platform-token',
      connector: (uri, {headers = const {}, protocols = const []}) async {
        dialed++;
        throw StateError('must not dial a revoked pairing');
      },
    );
    addTearDown(service.dispose);

    await service.connect('m_dev');
    await settle();

    expect(service.state, RemoteConnState.idle);
    expect(service.needsRepairing, isTrue);
    expect(service.lastError, RemoteSessionService.repairMessage);
    expect(dialed, 0);
    expect(requests, 1);
    expect(requests, lessThanOrEqualTo(2));

    // Revoked: a later connect stays silent on the network.
    await service.connect('m_dev');
    await settle();
    expect(dialed, 0);
    expect(requests, 1);
  });
}
