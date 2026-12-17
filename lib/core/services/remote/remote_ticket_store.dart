import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../database/business_preferences.dart';
import '../../models/relay_ticket.dart';
import 'secure_relay_store.dart';

/// Minimal key/value surface the ticket store needs.
///
/// Injected so tests never touch platform channels, and so the storage choice
/// stays in one class: `SharedPreferences` has a frozen allowlist in the
/// repository's static gate, and business preferences is the store everything
/// else already uses.
abstract interface class RelayKeyValueStore {
  String? read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// [RelayKeyValueStore] backed by the app's shared business preferences.
///
/// M1 keeps tickets here on purpose: `flutter_secure_storage` is out of scope
/// for this milestone. The refresh token is a 90-day plaintext secret, so this
/// store must never be included in a backup or a log dump.
class BusinessPreferencesRelayStore implements RelayKeyValueStore {
  const BusinessPreferencesRelayStore(this._preferences);

  final BusinessPreferences _preferences;

  @override
  String? read(String key) => _preferences.getString(key);

  @override
  Future<void> write(String key, String value) async {
    await _preferences.setString(key, value);
  }

  @override
  Future<void> delete(String key) async {
    await _preferences.remove(key);
  }
}

/// In-memory store for tests and for the pairing flow's dry runs.
class InMemoryRelayKeyValueStore implements RelayKeyValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  String? read(String key) => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

/// Persists relay tickets and the phone's own relay device id.
///
/// Two kinds of ticket exist per account:
/// * one scoped to **this phone** (`device_id = phone id`, `role = phone`),
///   which authorises `/relay/pairing/verify`;
/// * one per **paired desktop** (`device_id = desktop id`), which authorises
///   `/ws/phone?d=<desktop id>`.
///
/// They are keyed separately because a refresh request must repeat the same
/// `device_id` and `role`; a mismatch is answered with `403` on purpose.
class RemoteTicketStore {
  RemoteTicketStore({
    required RelayKeyValueStore store,
    RelayKeyValueStore? secureTickets,
    Uuid? uuid,
  }) : _store = store,
       _secureTickets = secureTickets,
       _uuid = uuid ?? const Uuid() {
    final secure = _secureTickets;
    if (secure is SecureRelayStore && !secure.hasLegacy) {
      // Default the one-time migration source to the plaintext store so the
      // assembly only needs to pass `secureTickets`.
      secure.attachLegacy(store);
    }
  }

  final RelayKeyValueStore _store;

  /// Where ticket keys (`<prefix>:<deviceId>:<role>`) live. When null the
  /// plaintext [_store] is used (tests / M1 behaviour).
  final RelayKeyValueStore? _secureTickets;
  final Uuid _uuid;

  /// Ticket keys go to the secure backend when one is given; the phone's own
  /// device id stays in [_store] (prefs) so wiping the Keystore does not
  /// rotate the phone id and turn every pairing into a mismatch.
  RelayKeyValueStore get _ticketBackend => _secureTickets ?? _store;

  static const String _ticketPrefix = 'remote_relay_ticket_v1';
  static const String _phoneDeviceIdKey = 'remote_phone_device_id_v1';

  String _ticketKey(String deviceId, String role) =>
      '$_ticketPrefix:$deviceId:$role';

  /// Awaits the secure backend's cache before a synchronous [load].
  ///
  /// [RelayKeyValueStore.read] stays synchronous; with a [SecureRelayStore]
  /// the ticket key must be read from the platform store first.
  Future<void> warmUp(String deviceId, {String role = 'phone'}) async {
    final secure = _secureTickets;
    if (secure is SecureRelayStore) {
      await secure.preload(<String>[_ticketKey(deviceId, role)]);
    }
  }

  RelayTicket? load(String deviceId, {String role = 'phone'}) {
    final raw = _ticketBackend.read(_ticketKey(deviceId, role));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return null;
      return RelayTicket.fromJson(decoded);
    } on FormatException {
      return null;
    }
  }

  Future<void> save(RelayTicket ticket) => _ticketBackend.write(
    _ticketKey(ticket.deviceId, ticket.role),
    jsonEncode(ticket.toJson()),
  );

  Future<void> clear(String deviceId, {String role = 'phone'}) =>
      _ticketBackend.delete(_ticketKey(deviceId, role));

  /// Stable id for this phone, created once and never rotated.
  ///
  /// The relay binds tickets to it, so regenerating it would orphan every
  /// existing pairing.
  Future<String> phoneDeviceId() async {
    final existing = _store.read(_phoneDeviceIdKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final created = _uuid.v4();
    await _store.write(_phoneDeviceIdKey, created);
    return created;
  }
}
