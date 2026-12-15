import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../../models/provider_oauth.dart';
import '../logging/flutter_logger.dart';
import 'oauth_callback.dart';
import 'oauth_cancellation.dart';
import 'oauth_failure.dart';
import 'oauth_pkce.dart';
import 'provider_oauth_adapter.dart';
import 'tokengine_device_id.dart';

/// Diagnostics for the account-name chain.
///
/// Goes to logcat through [debugPrint] and, when the user turns on the
/// "Flutter 日志" switch, into the in-app log viewer as well — otherwise
/// "为什么看不到用户名" can only be answered with a debugger attached.
/// Never pass tokens or field values here; status codes and booleans only.
void _logAccount(String line) {
  debugPrint(line);
  FlutterLogger.log(line, tag: 'ThinkBuddyAccount');
}

const tokengineAuthorizeUrl = '$tokengineOrigin/oauth/authorize';
const tokengineUserInfoUrl = '$tokengineOrigin/oauth/userinfo';
const tokengineRevokeUrl = '$tokengineOrigin/oauth/revoke';

/// Account fields shown on the ThinkBuddy account screen.
class TokengineProfile {
  const TokengineProfile({
    this.username,
    this.phone,
    this.balance,
    this.plan,
    this.relayToken,
  });

  /// Account username from `/oauth/userinfo`; the ThinkBuddy build shows it as
  /// the signed-in user's display name across the app.
  final String? username;
  final String? phone;
  final double? balance;
  final String? plan;

  /// Relay token (`sk-...`) that authorizes chat requests against the gateway.
  final String? relayToken;
}

/// OAuth 2.0 authorization code + PKCE adapter for the Tokengine platform.
///
/// The platform returns two credentials: a short-lived session pair
/// (`access_token` / `refresh_token`) and a long-lived relay token (`token`,
/// `sk-...`). Chat traffic only ever uses the relay token; the session pair
/// exists to refresh it and to read the account balance.
class TokengineOAuthAdapter extends ProviderOAuthAdapter {
  @override
  OAuthProvider get provider => OAuthProvider.thinkbuddy;

  @override
  Map<String, String> headers(ProviderOAuthCredentials credentials) => {
    'Authorization': 'Bearer ${credentials.requestToken}',
  };

  @override
  Future<ProviderOAuthCredentials> login(
    OAuthWire wire,
    OAuthCancellation cancellation,
    OAuthPromptHandler onPrompt, {
    bool deviceCode = true,
    OAuthUrlLauncher? launcher,
  }) => _browserLogin(
    wire,
    cancellation,
    onPrompt,
    launcher ?? (uri) => launchUrl(uri, mode: LaunchMode.externalApplication),
  );

  Future<ProviderOAuthCredentials> _browserLogin(
    OAuthWire wire,
    OAuthCancellation cancellation,
    OAuthPromptHandler onPrompt,
    OAuthUrlLauncher launcher,
  ) => oauthAtStage(ProviderOAuthStage.prepareBrowser, () async {
    // RFC 8252 loopback redirect: the port is chosen when the listener binds and
    // substituted into the redirect URI the platform redirects back to.
    final callback = await openOAuthCallback(
      Uri.parse(tokengineOrigin),
      loopbackRedirect: Uri.parse('http://127.0.0.1:0/authorize'),
    );
    unawaited(cancellation.whenCancelled.then((_) => callback.close()));
    return oauthAtStage(ProviderOAuthStage.browserAuthorization, () async {
      try {
        final verifier = oauthRandomString(32);
        final state = oauthRandomString(24);
        final machineId = await TokengineDeviceId.read();
        final redirect = callback.redirectUri;
        final url = Uri.parse(tokengineAuthorizeUrl).replace(
          queryParameters: {
            'client_id': provider.clientId,
            'response_type': 'code',
            'redirect_uri': redirect.toString(),
            'scope': provider.scope,
            'state': state,
            'code_challenge': oauthPkceChallenge(verifier),
            'code_challenge_method': 'S256',
            'machine_id': machineId,
            'auth_type': 'local',
            'login_channel': 'native_desktop',
          },
        );
        cancellation.check();
        debugPrint(
          '[OAuth] authorize: client=${provider.clientId} redirect=$redirect'
          ' state=${state.substring(0, 6)}…',
        );
        await onPrompt(OAuthLoginPrompt(url: url, browserAuthorization: true));
        cancellation.check();
        final received = await Future.any<Uri>([
          callback.authorize(url, const Duration(minutes: 10), launcher),
          cancellation.whenCancelled.then(
            (_) => throw const ProviderOAuthException(
              ProviderOAuthFailure.cancelled,
            ),
          ),
        ]);
        cancellation.check();
        // Booleans only: the code, the verifier and any token never reach the
        // log. This line is what tells a platform rejection apart from a
        // device-side failure without a debugger attached.
        debugPrint(
          '[OAuth] callback: hasCode=${oauthString(received.queryParameters['code']) != null}'
          ' error=${received.queryParameters['error'] ?? '-'}'
          ' stateMatch=${received.queryParameters['state'] == state}',
        );
        if (received.queryParameters['state'] != state) {
          throw const ProviderOAuthException(
            ProviderOAuthFailure.invalidResponse,
          );
        }
        final denial = received.queryParameters['error'];
        if (denial != null) {
          throw ProviderOAuthException(
            denial == 'access_denied'
                ? ProviderOAuthFailure.denied
                : ProviderOAuthFailure.invalidResponse,
            code: denial,
            message: received.queryParameters['error_description'],
          );
        }
        final code = oauthString(received.queryParameters['code']);
        if (code == null) {
          throw const ProviderOAuthException(
            ProviderOAuthFailure.denied,
            code: 'missing_code',
            message: 'The browser returned no authorization code.',
          );
        }
        return await _exchange(wire, code, verifier, redirect, machineId);
      } on OAuthCallbackException catch (error) {
        throw ProviderOAuthException(
          error.cancelled
              ? ProviderOAuthFailure.cancelled
              : ProviderOAuthFailure.invalidResponse,
          code: error.code,
          message: error.cancelled ? null : error.message,
        );
      } on TimeoutException {
        throw const ProviderOAuthException(ProviderOAuthFailure.timeout);
      } finally {
        await callback.close();
      }
    });
  });

  Future<ProviderOAuthCredentials> _exchange(
    OAuthWire wire,
    String code,
    String verifier,
    Uri redirect,
    String machineId,
  ) => oauthAtStage(ProviderOAuthStage.exchangeToken, () async {
    final result = await wire.request(
      provider.tokenEndpoint,
      form: {
        'grant_type': 'authorization_code',
        'client_id': provider.clientId,
        'code': code,
        'code_verifier': verifier,
        'redirect_uri': redirect.toString(),
        'machine_id': machineId,
      },
      timeout: tokenRequestTimeout,
    );
    debugPrint('[OAuth] token exchange status=${result.status}');
    if (!result.ok) throw _failure(result);
    final saved = credentials(result.data, deviceId: machineId);
    // The relay token travels either in the token response (`token`) or in
    // /oauth/userinfo (`ai_token`). The userinfo call is best effort: the spec
    // marks it optional, and a missing relay token anywhere still fails loudly
    // rather than leaving a signed-in app whose chats all answer 401.
    TokengineProfile? info;
    try {
      info = await profile(wire, saved);
    } on ProviderOAuthException {
      info = null;
    }
    final relay = info?.relayToken ?? saved.apiToken;
    if (relay == null) {
      throw const ProviderOAuthException(
        ProviderOAuthFailure.invalidResponse,
        code: 'missing_relay_token',
        message: 'The account service did not return a relay token.',
      );
    }
    return saved.copyWith(apiToken: relay, email: saved.email ?? info?.phone);
  });

  @override
  Future<ProviderOAuthCredentials> refresh(
    OAuthWire wire,
    ProviderOAuthCredentials stored,
  ) => oauthAtStage(ProviderOAuthStage.refreshToken, () async {
    final machineId = stored.deviceId ?? await TokengineDeviceId.read();
    final response = await wire.request(
      provider.tokenEndpoint,
      form: {
        'grant_type': 'refresh_token',
        'client_id': provider.clientId,
        'refresh_token': stored.refreshToken,
        'scope': provider.scope,
        'machine_id': machineId,
      },
      timeout: tokenRequestTimeout,
    );
    if (!response.ok) throw _failure(response, stored);
    return credentials(response.data, stored: stored, deviceId: machineId);
  });

  @override
  ProviderOAuthCredentials credentials(
    Map<String, dynamic> data, {
    ProviderOAuthCredentials? stored,
    String? deviceId,
  }) {
    final access = oauthString(data['access_token']);
    final refresh = oauthString(data['refresh_token']) ?? stored?.refreshToken;
    final relay =
        oauthString(data['token']) ??
        oauthString(oauthMap(data['user'])['ai_token']) ??
        stored?.apiToken;
    final expires = oauthNumber(data['expires_in']) ?? 900;
    if (access == null || refresh == null) {
      throw const ProviderOAuthException(ProviderOAuthFailure.invalidResponse);
    }
    final user = oauthMap(data['user']);
    final claims = oauthTokenClaims(access);
    return ProviderOAuthCredentials(
      accessToken: access,
      refreshToken: refresh,
      apiToken: relay,
      expiresAt: DateTime.now().add(Duration(seconds: expires.toInt())),
      sessionId: stored?.sessionId ?? const Uuid().v4(),
      accountId:
          oauthString(user['id']) ??
          oauthString(claims['user_id']) ??
          oauthString(claims['sub']) ??
          stored?.accountId,
      // The platform account is a phone number; the provider row shows it where
      // other providers show an email.
      email: oauthString(user['phone']) ?? stored?.email,
      plan: oauthString(user['plan']) ?? stored?.plan,
      deviceId: deviceId ?? stored?.deviceId,
    );
  }

  /// Only chat models reach the picker: `model_type` 1 is text-to-text, while
  /// 2/3/6/7 are image/video/speech and 4 is rerank, which this client cannot
  /// call. A missing type is treated as text-to-text.
  @override
  Future<List<Map<String, dynamic>>> models(
    OAuthWire wire,
    ProviderOAuthCredentials credentials,
  ) async {
    final result = await get(wire, '${provider.baseUrl}/models', credentials);
    final data = result['data'] ?? result['models'];
    if (data is! List) {
      throw const ProviderOAuthException(ProviderOAuthFailure.invalidResponse);
    }
    return [
      for (final row in data.whereType<Map>())
        if (_isChatModel(row)) row.cast<String, dynamic>(),
    ];
  }

  static bool _isChatModel(Map row) {
    final raw = row['model_type'];
    final type = raw is num ? raw.toInt() : int.tryParse('$raw');
    return type == null || type == 0 || type == 1;
  }

  /// Balance is not a usage window, so the reply footer gets no gauge; the
  /// account screen reads it through [profile].
  @override
  Future<ProviderUsageSnapshot> usage(
    OAuthWire wire,
    ProviderOAuthCredentials credentials, {
    ProviderUsageSnapshot? previous,
  }) async =>
      throw const ProviderOAuthException(ProviderOAuthFailure.usageUnavailable);

  Future<TokengineProfile> profile(
    OAuthWire wire,
    ProviderOAuthCredentials credentials,
  ) async {
    final result = await wire.request(
      tokengineUserInfoUrl,
      headers: {'Authorization': 'Bearer ${credentials.accessToken}'},
    );
    if (!result.ok) {
      // 状态码而已，不带任何凭据。用户名不显示时，这一行用来区分
      // "userinfo 请求失败（多半是 accessToken 过期）" 和 "请求成功但字段为空"。
      _logAccount('[ThinkBuddy] userinfo failed status=${result.status}');
      throw _failure(result, credentials);
    }
    // 网关可能把用户对象平铺在根上，也可能包一层 `data`（同一个后端的不同
    // 版本都这么干过）；两种都认，否则 /oauth/userinfo 成功也读不出用户名。
    final data = result.data;
    final nested = data['data'];
    final body = nested is Map ? oauthMap(nested) : data;
    final user = oauthMap(body['user']).isNotEmpty
        ? oauthMap(body['user'])
        : oauthMap(data['user']);

    String? pick(List<Object?> candidates) {
      for (final value in candidates) {
        final text = oauthString(value);
        if (text != null) return text;
      }
      return null;
    }

    final username = pick([
      body['username'],
      user['username'],
      body['display_name'],
      user['display_name'],
      body['nickname'],
      user['nickname'],
      body['name'],
      user['name'],
    ]);
    if (username == null) {
      // 只打字段名，不打值：用来确认接口到底返回了哪些键。
      _logAccount(
        '[ThinkBuddy] userinfo has no username, keys=${body.keys.toList()}',
      );
    }
    return TokengineProfile(
      username: username,
      phone: pick([body['phone'], user['phone']]),
      balance: oauthNumber(body['balance']) ?? oauthNumber(user['balance']),
      plan: pick([body['plan'], user['plan']]),
      relayToken: pick([body['ai_token'], user['ai_token']]),
    );
  }

  Future<void> revoke(
    OAuthWire wire,
    ProviderOAuthCredentials credentials,
  ) async {
    await wire.request(
      tokengineRevokeUrl,
      form: {
        'grant_type': 'refresh_token',
        'client_id': provider.clientId,
        'token': credentials.refreshToken,
        'machine_id': await TokengineDeviceId.read(),
      },
    );
  }

  ProviderOAuthException _failure(
    OAuthWireResponse response, [
    ProviderOAuthCredentials? credentials,
  ]) {
    final data = response.data;
    final error =
        oauthString(data['error']) ??
        oauthString(oauthMap(data['error'])['code']);
    final description =
        oauthString(data['error_description']) ??
        oauthString(oauthMap(data['error'])['message']);
    final loginRequired =
        response.status == 401 ||
        {
          'invalid_grant',
          'invalid_token',
          'refresh_token_reused',
          'refresh_token_expired',
          'refresh_token_invalid',
        }.contains(error);
    return ProviderOAuthException(
      loginRequired
          ? ProviderOAuthFailure.loginRequired
          : ProviderOAuthFailure.requestRejected,
      statusCode: response.status,
      code: error,
      message: description,
    );
  }
}
