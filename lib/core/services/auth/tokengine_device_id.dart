import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Stable per-install device fingerprint sent as `machine_id`.
///
/// The platform binds issued relay tokens to this value and accepts it on
/// refresh and revoke, so it must survive restarts. It is created once and
/// never rotated: revoking on the platform is scoped by this id.
class TokengineDeviceId {
  TokengineDeviceId._();

  static const String storageKey = 'tokengine_machine_id';
  static String? _cached;

  static Future<String> read() async {
    final cached = _cached;
    if (cached != null) return cached;
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(storageKey)?.trim();
    if (stored != null && stored.isNotEmpty) {
      _cached = stored;
      return stored;
    }
    final created = const Uuid().v4();
    await prefs.setString(storageKey, created);
    _cached = created;
    return created;
  }
}
