import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../providers/settings_provider.dart';
import '../logging/flutter_logger.dart';
import 'provider_oauth_adapter.dart';
import 'provider_oauth_service.dart';
import 'tokengine_oauth_adapter.dart';

enum TokengineAuthStatus { checking, signedOut, authorizing, signedIn }

/// Sign-in state for the ThinkBuddy build.
///
/// The app has exactly one provider (`thinkbuddy`) and one account, so this is a
/// thin orchestrator over [ProviderOAuthService]: it creates the provider row,
/// runs the PKCE flow, syncs the relay model catalog, and applies the default
/// model. Credential persistence, refresh and 401 recovery stay in
/// [ProviderOAuthService].
class TokengineSession extends ChangeNotifier {
  TokengineSession._();

  static final TokengineSession instance = TokengineSession._();

  static const String providerId = 'thinkbuddy';

  SettingsProvider? _settings;
  TokengineAuthStatus _status = TokengineAuthStatus.checking;
  ProviderOAuthException? _failure;
  OAuthCancellation? _cancellation;
  TokengineProfile? _profile;
  bool _profileLoading = false;
  bool _restored = false;

  TokengineAuthStatus get status => _status;
  ProviderOAuthException? get failure => _failure;
  TokengineProfile? get profile => _profile;
  bool get profileLoading => _profileLoading;

  ProviderConfig? get config => _settings?.providerConfigs[providerId];

  ProviderOAuthCredentials? get credentials => config?.oauthCredentials;

  String? get accountLabel =>
      _profile?.phone ?? credentials?.email ?? credentials?.accountId;

  /// Name shown for the signed-in user across the sidebar, avatar and chat.
  ///
  /// `/oauth/userinfo` returns the account `username`. The stored phone and
  /// account id are fallbacks for the brief window before that call completes
  /// and for sessions restored from older builds.
  String? get displayName =>
      _profile?.username ??
      credentials?.email ??
      _profile?.phone ??
      credentials?.accountId;

  void bind(SettingsProvider settings) {
    if (identical(settings, _settings)) return;
    _settings = settings;
    _restored = false;
    _status = TokengineAuthStatus.checking;
  }

  void unbind(SettingsProvider settings) {
    if (!identical(settings, _settings)) return;
    _cancellation?.cancel();
    _settings = null;
    _profile = null;
    _status = TokengineAuthStatus.checking;
  }

  /// Resumes a stored session instead of asking the user to sign in again.
  Future<void> restore() async {
    final settings = _settings;
    if (settings == null || _restored) return;
    _restored = true;
    // Provider configs are read from preferences; wait for that load so a
    // returning user never lands on the sign-in wall.
    await settings.loaded;
    if (!identical(settings, _settings)) return;
    final stored = settings.providerConfigs[providerId];
    final saved = stored?.oauthCredentials;
    if (stored == null || saved == null || saved.requiresLogin) {
      _status = TokengineAuthStatus.signedOut;
      notifyListeners();
      return;
    }
    try {
      final resolved = await ProviderOAuthService.instance.resolve(stored);
      if (!identical(settings, _settings)) return;
      final current = settings.providerConfigs[providerId];
      if (current != null &&
          resolved.apiKey.isNotEmpty &&
          resolved.apiKey != current.apiKey) {
        await settings.setProviderConfig(
          providerId,
          current.copyWith(apiKey: resolved.apiKey),
        );
      }
      _status = TokengineAuthStatus.signedIn;
      notifyListeners();
      // A stored session keeps its model choice, but a choice the relay no
      // longer lists has to be replaced or every send answers 404.
      unawaited(_refreshModelsThenRepair(settings));
      unawaited(refreshProfile());
    } on ProviderOAuthException catch (error) {
      if (!identical(settings, _settings)) return;
      if (error.kind == ProviderOAuthFailure.loginRequired) {
        await _clearLocal();
        _failure = error;
        _status = TokengineAuthStatus.signedOut;
      } else {
        // Offline or transient failure: keep the stored session so chat can
        // retry once the network is back.
        _status = TokengineAuthStatus.signedIn;
        unawaited(refreshProfile());
      }
      notifyListeners();
    }
  }

  Future<void> signIn() async {
    final settings = _settings;
    if (settings == null || _status == TokengineAuthStatus.authorizing) return;
    // The first tap can race the initial settings load. Writing the provider row
    // before that load finishes lets the load result overwrite the write.
    await settings.loaded;
    if (!identical(settings, _settings)) return;
    // A second tap during that await starts no second session.
    if (_status == TokengineAuthStatus.authorizing) return;
    _failure = null;
    _status = TokengineAuthStatus.authorizing;
    notifyListeners();
    debugPrint('ThinkBuddy sign-in: starting');
    final cancellation = OAuthCancellation();
    _cancellation = cancellation;
    try {
      await _ensureProviderRow(settings);
      final saved = await ProviderOAuthService.instance.login(
        provider: OAuthProvider.thinkbuddy,
        providerId: providerId,
        deviceCode: false,
        cancellation: cancellation,
        // The callback bridge opens the browser itself.
        onPrompt: (_) {},
      );
      if (!identical(settings, _settings)) return;
      final relay = saved.oauthCredentials?.requestToken ?? '';
      await settings.setProviderConfig(
        providerId,
        saved.copyWith(apiKey: relay),
      );
      await settings.setProvidersOrder([
        providerId,
        ...settings.providersOrder.where((id) => id != providerId),
      ]);
      await _applyDefaultModel(settings);
      _status = TokengineAuthStatus.signedIn;
      notifyListeners();
      debugPrint('ThinkBuddy sign-in: signed in, provider configured');
      unawaited(refreshProfile());
    } on ProviderOAuthException catch (error) {
      // Mirrors the sign-in diagnostics line into logcat so a rejected sign-in
      // can be diagnosed without a debugger attached.
      debugPrint(
        'ThinkBuddy sign-in failed: $error'
        '${error.code == null ? '' : ' code=${error.code}'}'
        '${error.message == null ? '' : ' message=${error.message}'}',
      );
      _failure = error;
      _status = TokengineAuthStatus.signedOut;
      notifyListeners();
    } catch (error, stack) {
      // Exception and stack only: no request headers, authorization code, or
      // token is ever formatted into these lines.
      debugPrint('ThinkBuddy sign-in: unexpected error: $error');
      debugPrint('ThinkBuddy sign-in: stack trace: $stack');
      _failure = const ProviderOAuthException(
        ProviderOAuthFailure.invalidResponse,
      );
      _status = TokengineAuthStatus.signedOut;
      notifyListeners();
    } finally {
      if (identical(_cancellation, cancellation)) _cancellation = null;
    }
  }

  void cancelSignIn() => _cancellation?.cancel();

  Future<void> signOut() async {
    final settings = _settings;
    if (settings == null) return;
    final saved = settings.providerConfigs[providerId]?.oauthCredentials;
    if (saved != null) {
      final client = http.Client();
      try {
        await TokengineOAuthAdapter()
            .revoke(OAuthWire(client), saved)
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        // Revocation is best effort; local sign-out must not depend on it.
      } finally {
        client.close();
      }
    }
    await _clearLocal();
    _failure = null;
    _status = TokengineAuthStatus.signedOut;
    notifyListeners();
  }

  Future<void> refreshProfile() async {
    final saved = credentials;
    if (saved == null || _profileLoading) return;
    _profileLoading = true;
    notifyListeners();
    final client = http.Client();
    try {
      final profile = await TokengineOAuthAdapter()
          .profile(OAuthWire(client), saved)
          .timeout(const Duration(seconds: 15));
      if (credentials?.sessionId == saved.sessionId) _profile = profile;
      // 布尔而不是值：账号名不显示时，看这一行就知道是"接口没给 username"
      // 还是"请求根本没成功"（上一行 userinfo failed）。
      _logProfile(
        '[ThinkBuddy] userinfo ok: username=${profile.username != null} '
        'phone=${profile.phone != null} relay=${profile.relayToken != null}',
      );
    } catch (error) {
      // Balance is advisory; the sign-in state does not depend on it. But this
      // used to be silent, which made "为什么看不到用户名" impossible to answer
      // without a debugger — the name comes from the same response.
      _logProfile('[ThinkBuddy] refreshProfile failed: $error');
    } finally {
      client.close();
      _profileLoading = false;
      notifyListeners();
    }
  }

  Future<void> _ensureProviderRow(SettingsProvider settings) async {
    final existing = settings.providerConfigs[providerId];
    if (existing != null) {
      if (existing.oauthProvider == OAuthProvider.thinkbuddy) return;
      await settings.removeProviderConfig(providerId);
    }
    await settings.setProviderConfig(
      providerId,
      ProviderConfig(
        id: providerId,
        enabled: true,
        name: OAuthProvider.thinkbuddy.displayName,
        apiKey: '',
        baseUrl: tokengineApiBaseUrl,
        providerType: ProviderKind.openai,
        oauthProvider: OAuthProvider.thinkbuddy,
        useResponseApi: false,
        avatarType: 'icon',
        avatarValue: OAuthProvider.thinkbuddy.icon,
      ),
    );
  }

  /// Syncs the relay catalog, then selects the model the first chat starts on.
  ///
  /// Preference order: the catalog's first DeepSeek text-to-text model, then the
  /// catalog's first entry, and only when the catalog is empty (or the sync
  /// itself failed) the hard-coded [tokengineDefaultModelId]. The relay only
  /// lists models it can serve, so starting from the catalog is what keeps a
  /// retired model id from becoming the default and turning every send into a
  /// 404.
  Future<void> _applyDefaultModel(SettingsProvider settings) async {
    final synced = await _refreshModels();
    final current = settings.providerConfigs[providerId];
    if (current == null) return;
    final target = synced && current.models.isNotEmpty
        ? _preferredModelId(current.models)
        : tokengineDefaultModelId;
    if (!current.models.contains(target)) {
      // Offline fallback only: keep the default selectable so the relay can
      // answer with a readable error instead of sending no model at all.
      await settings.setProviderConfig(
        providerId,
        current.copyWith(models: [...current.models, target]),
      );
    }
    await settings.setCurrentModel(providerId, target);
  }

  /// First DeepSeek entry in the catalog, otherwise the catalog's first entry.
  ///
  /// [models] only ever holds text-to-text ids and is never empty here.
  String _preferredModelId(List<String> models) {
    for (final id in models) {
      if (id.toLowerCase().contains('deepseek')) return id;
    }
    return models.first;
  }

  Future<bool> _refreshModels() async {
    try {
      await ProviderOAuthService.instance.syncModels(providerId);
      return true;
    } catch (_) {
      // A catalog failure never blocks sign-in.
      return false;
    } finally {
      notifyListeners();
    }
  }

  /// Refreshes the catalog, then swaps out a selection the relay dropped.
  ///
  /// Only runs when the sync actually landed, and only replaces a model that is
  /// absent from the fresh catalog: a selection the relay still lists is the
  /// user's choice and must survive app restarts.
  Future<void> _refreshModelsThenRepair(SettingsProvider settings) async {
    if (!await _refreshModels()) return;
    if (!identical(settings, _settings)) return;
    final current = settings.providerConfigs[providerId];
    if (current == null || current.models.isEmpty) return;
    if (settings.currentModelProvider != providerId) return;
    final selected = settings.currentModelId;
    if (selected != null && current.models.contains(selected)) return;
    await settings.setCurrentModel(
      providerId,
      _preferredModelId(current.models),
    );
  }

  Future<void> _clearLocal() async {
    final settings = _settings;
    if (settings == null) return;
    _profile = null;
    if (settings.providerConfigs[providerId] != null) {
      await settings.removeProviderConfig(providerId);
    }
    if (settings.currentModelProvider == providerId) {
      await settings.resetCurrentModel();
    }
  }
}

/// See the note on `_logAccount` in `tokengine_oauth_adapter.dart`: logcat plus,
/// when the user enables the "Flutter 日志" switch, the in-app log viewer.
void _logProfile(String line) {
  debugPrint(line);
  FlutterLogger.log(line, tag: 'ThinkBuddyAccount');
}
