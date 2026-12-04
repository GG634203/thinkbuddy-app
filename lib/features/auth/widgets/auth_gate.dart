import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/branding/app_brand.dart';
import '../../../core/services/auth/tokengine_auth_service.dart';
import '../pages/login_page.dart';

/// Decides between the launch placeholder, the sign-in wall and the app.
///
/// Sign-in is mandatory in this build: there is no "continue without an account"
/// path, because every model is served by the ThinkBuddy relay.
class AuthGate extends StatefulWidget {
  const AuthGate({super.key, required this.child});

  final Widget child;

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) TokengineSession.instance.restore();
    });
  }

  @override
  Widget build(BuildContext context) {
    final status = context.watch<TokengineSession>().status;
    return switch (status) {
      TokengineAuthStatus.signedIn => widget.child,
      TokengineAuthStatus.checking => const _LaunchPlaceholder(),
      TokengineAuthStatus.authorizing ||
      TokengineAuthStatus.signedOut => const LoginPage(),
    };
  }
}

/// Brief brand screen while a stored session is validated, so a returning user
/// never sees the sign-in wall flicker.
class _LaunchPlaceholder extends StatelessWidget {
  const _LaunchPlaceholder();

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: cs.surface,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const BrandMark(size: 96),
            const SizedBox(height: 20),
            Text(
              AppBrand.appName,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
