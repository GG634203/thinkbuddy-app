import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/branding/app_brand.dart';
import '../../../core/models/provider_oauth.dart';
import '../../../core/services/auth/tokengine_auth_service.dart';
import '../../../l10n/app_localizations.dart';

/// Sign-in wall shown before the app opens.
///
/// White canvas, black outline mark, single primary action: the visual language
/// follows the owl artwork rather than the app's M3 surfaces, so the first screen
/// reads as a product splash instead of a settings dialog.
class LoginPage extends StatelessWidget {
  const LoginPage({super.key});

  @override
  Widget build(BuildContext context) {
    final session = context.watch<TokengineSession>();
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final authorizing = session.status == TokengineAuthStatus.authorizing;

    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Center(child: BrandMark(size: 112)),
                  const SizedBox(height: 28),
                  Text(
                    AppBrand.appName,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.5,
                      color: cs.onSurface,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    l10n.signInTagline,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 36),
                  if (authorizing)
                    _Waiting(l10n: l10n, onCancel: session.cancelSignIn)
                  else
                    _PrimaryButton(
                      label: session.failure == null
                          ? l10n.signInButton
                          : l10n.signInRetry,
                      onPressed: session.signIn,
                    ),
                  if (!authorizing && session.failure != null) ...[
                    const SizedBox(height: 16),
                    Text(
                      _errorText(l10n, session.failure!),
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: cs.error),
                    ),
                    _FailureDetails(failure: session.failure!),
                  ],
                  const SizedBox(height: 40),
                  Text(
                    '© ${AppBrand.appName}',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _errorText(AppLocalizations l10n, ProviderOAuthException failure) {
    // Device-side failures have their own wording; the account service was
    // never reached, so "rejected this sign-in" would be misleading.
    switch (failure.code) {
      case 'no_browser' || 'browser_error':
        return l10n.signInBrowserUnavailable;
      case 'unauthorized_client' || 'invalid_client':
        return l10n.signInClientError;
    }
    return switch (failure.kind) {
      ProviderOAuthFailure.cancelled => l10n.signInCancelled,
      ProviderOAuthFailure.timeout => l10n.signInTimeout,
      ProviderOAuthFailure.network => l10n.signInNetworkError,
      ProviderOAuthFailure.invalidResponse ||
      ProviderOAuthFailure.requestRejected => l10n.signInDenied,
      ProviderOAuthFailure.denied ||
      ProviderOAuthFailure.loginRequired ||
      ProviderOAuthFailure.quotaExceeded => l10n.signInDenied,
      ProviderOAuthFailure.usageUnavailable => l10n.signInFailed,
    };
  }
}

/// One line of machine-readable context under the sign-in error.
///
/// The account service reports failures as OAuth error codes, and the native
/// layer reports its own; without them a rejected sign-in is indistinguishable
/// from a broken browser. None of these fields ever hold a token.
class _FailureDetails extends StatelessWidget {
  const _FailureDetails({required this.failure});

  final ProviderOAuthException failure;

  @override
  Widget build(BuildContext context) {
    final parts = [
      if (failure.stage != null) failure.stage!.name,
      if (failure.code != null && failure.code!.isNotEmpty) failure.code!,
      if (failure.statusCode != null) 'HTTP ${failure.statusCode}',
      if (failure.message != null && failure.message!.isNotEmpty)
        failure.message!,
    ];
    if (parts.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        parts.join(' · '),
        key: const ValueKey('sign-in-failure-details'),
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 11,
          height: 1.4,
          color: Theme.of(
            context,
          ).colorScheme.onSurfaceVariant.withValues(alpha: 0.75),
        ),
      ),
    );
  }
}

/// Rounded owl mark shared by the sign-in screen and the launch placeholder.
class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.size = 96});

  final double size;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.24),
      child: Image.asset(
        AppBrand.logoAsset,
        width: size,
        height: size,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.high,
      ),
    );
  }
}

class _PrimaryButton extends StatelessWidget {
  const _PrimaryButton({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 52,
      child: FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          backgroundColor: cs.onSurface,
          foregroundColor: cs.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        child: Text(label),
      ),
    );
  }
}

class _Waiting extends StatelessWidget {
  const _Waiting({required this.l10n, required this.onCancel});

  final AppLocalizations l10n;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(cs.onSurfaceVariant),
              ),
            ),
            const SizedBox(width: 10),
            Flexible(
              child: Text(
                l10n.signInWaiting,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        TextButton(onPressed: onCancel, child: Text(l10n.signInCancel)),
      ],
    );
  }
}
