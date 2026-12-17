import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'remote_ticket_store.dart';

/// Async key/value surface backed by the platform Keystore / Keychain.
///
/// A thin interface so tests can inject an in-memory fake and simulate a
/// wiped Keystore or a failing write without touching platform channels.
abstract interface class SecureKeyValue {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// [SecureKeyValue] over `flutter_secure_storage` (Android Keystore /
/// iOS Keychain). Only single-key operations are used — never `readAll`, so
/// the ticket store does not enumerate unrelated secrets.
class FlutterSecureKeyValue implements SecureKeyValue {
  FlutterSecureKeyValue({FlutterSecureStorage? storage})
    : _storage =
          storage ??
          const FlutterSecureStorage(
            iOptions: IOSOptions(
              accessibility: KeychainAccessibility.first_unlock_this_device,
            ),
          );

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// [RelayKeyValueStore] whose values live in the platform secure storage.
///
/// [RelayKeyValueStore.read] is synchronous by design, so secure values are
/// awaited into a cache first through [preload]; [read] only ever serves the
/// cache. A legacy plaintext store (the M1 business-preferences store) can be
/// attached for a one-time migration: when the secure slot is empty and the
/// legacy slot has a value, the value is written to secure storage first and
/// the plaintext copy is deleted only after that write succeeds.
///
/// Failures never throw to the caller: a secure read failure leaves the key
/// absent (the caller re-mints a ticket), and a secure write failure keeps the
/// value in memory so the current session keeps working.
class SecureRelayStore implements RelayKeyValueStore {
  SecureRelayStore({required SecureKeyValue secure, RelayKeyValueStore? legacy})
    : _secure = secure,
      _legacy = legacy;

  final SecureKeyValue _secure;
  RelayKeyValueStore? _legacy;
  final Map<String, String> _cache = <String, String>{};
  final Set<String> _loaded = <String>{};

  /// Whether a plaintext fallback store was provided for migration.
  bool get hasLegacy => _legacy != null;

  /// Used by [RemoteTicketStore] to default the migration source to its own
  /// plaintext store when the caller did not pass one explicitly.
  void attachLegacy(RelayKeyValueStore legacy) {
    _legacy ??= legacy;
  }

  /// Loads [keys] from secure storage into the cache, migrating from the
  /// legacy store when needed. Never throws.
  Future<void> preload(Iterable<String> keys) async {
    for (final key in keys) {
      if (_loaded.contains(key)) continue;
      String? value;
      try {
        value = await _secure.read(key);
      } on Object catch (error) {
        _log('relay secure read failed: ${error.runtimeType}');
        value = null;
      }
      final legacy = _legacy;
      if (value != null && legacy != null) {
        // Secure storage already holds the value; drop any stale plaintext
        // copy left behind by an interrupted earlier migration.
        try {
          await legacy.delete(key);
        } on Object catch (error) {
          _log('relay legacy cleanup failed: ${error.runtimeType}');
        }
      }
      if (value == null && legacy != null) {
        final old = legacy.read(key);
        if (old != null) {
          try {
            await _secure.write(key, old);
            await legacy.delete(key);
          } on Object catch (error) {
            // Keep the plaintext copy when the secure write failed: reading
            // the ticket still works from legacy instead of losing it.
            _log('relay secure migrate write failed: ${error.runtimeType}');
          }
          value = old;
        }
      }
      if (value != null) _cache[key] = value;
      _loaded.add(key);
    }
  }

  @override
  String? read(String key) => _cache[key];

  @override
  Future<void> write(String key, String value) async {
    _cache[key] = value;
    _loaded.add(key);
    try {
      await _secure.write(key, value);
    } on Object catch (error) {
      _log('relay secure write failed: ${error.runtimeType}');
    }
  }

  @override
  Future<void> delete(String key) async {
    _cache.remove(key);
    _loaded.add(key);
    try {
      await _secure.delete(key);
    } on Object catch (error) {
      _log('relay secure delete failed: ${error.runtimeType}');
    }
  }

  void _log(String message) {
    if (kDebugMode) debugPrint('[remote] $message');
  }
}
