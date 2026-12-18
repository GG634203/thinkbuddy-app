import 'package:flutter/foundation.dart';

import '../auth/provider_oauth_service.dart';
import '../auth/tokengine_auth_service.dart';

/// Base URL of the **device relay** (`relay.device-base-url` on the server).
///
/// This is a different service from the model gateway relay
/// (`ProviderConfig.relayBase`, tokens starting with `sk-`): different host,
/// different token, different lifetime. Sharing a variable between the two
/// produces `wss://https://…` URLs and is exactly the bug this constant's name
/// is meant to prevent.
///
/// Defaults to the production device relay so GitHub-built artifacts work out of
/// the box. For local development override it at build time — `10.0.2.2` is the
/// Android emulator's alias for the host loopback, a physical phone needs the
/// PC's LAN address:
///
/// ```
/// flutter run --dart-define=DEVICE_RELAY_BASE=http://192.168.1.20:8080
/// ```
const String deviceRelayBaseUrl = String.fromEnvironment(
  'DEVICE_RELAY_BASE',
  defaultValue: 'https://thinkbuddy-relay.hanyoai.com',
);

/// Parsed [deviceRelayBaseUrl], tolerating a trailing slash.
Uri deviceRelayBaseUri() => Uri.parse(deviceRelayBaseUrl);

/// The platform token the relay accepts: the ThinkBuddy OAuth **access token**,
/// never the `sk-…` relay token.
///
/// The relay validates it with `GET /oauth/userinfo` and keys the ticket on the
/// returned `sub`, so this must be the same credential the app itself uses for
/// that call. A relayed model token (`apiToken`) would be rejected there.
///
/// Returns null when nobody is signed in — pairing cannot proceed, and saying
/// so is better than sending an empty bearer.
Future<String?> currentPlatformAccessToken() async {
  final session = TokengineSession.instance;
  final config = session.config;
  if (config == null) return null;

  final credentials = session.credentials;
  if (credentials == null || credentials.requiresLogin) return null;
  var token = credentials.accessToken;

  if (credentials.shouldRefresh(DateTime.now())) {
    try {
      final refreshed = await ProviderOAuthService.instance.resolve(config);
      final next = refreshed.oauthCredentials;
      if (next != null && next.accessToken.isNotEmpty) {
        token = next.accessToken;
      }
    } on Object catch (error) {
      // Fall through with the token we have: the relay decides whether it is
      // still good, and its 401 is a more precise answer than ours.
      debugPrint('[remote] platform token refresh failed: $error');
    }
  }
  return token.isEmpty ? null : token;
}
