import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/user_provider.dart';
import '../../../core/services/auth/tokengine_auth_service.dart';

/// Mirrors the signed-in ThinkBuddy account name into [UserProvider].
///
/// The sidebar, avatar, chat bubbles, message export and prompt placeholders
/// all read [UserProvider.name], so syncing once here keeps every surface on
/// the same account name. The name comes from `/oauth/userinfo`'s `username`;
/// a user-edited name in [UserProvider] always wins.
class AccountNameSync extends StatefulWidget {
  const AccountNameSync({super.key, required this.child});

  final Widget child;

  @override
  State<AccountNameSync> createState() => _AccountNameSyncState();
}

class _AccountNameSyncState extends State<AccountNameSync> {
  TokengineSession? _session;
  late final VoidCallback _onSessionChanged = _scheduleSync;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final session = Provider.of<TokengineSession>(context, listen: false);
    if (identical(session, _session)) return;
    _session?.removeListener(_onSessionChanged);
    _session = session;
    _session!.addListener(_onSessionChanged);
    _scheduleSync();
  }

  @override
  void dispose() {
    _session?.removeListener(_onSessionChanged);
    super.dispose();
  }

  /// Session updates can arrive while the tree is building (the first
  /// post-restore notification, for example), so apply them after the frame.
  void _scheduleSync() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final session = _session;
      if (session == null) return;
      final user = Provider.of<UserProvider>(context, listen: false);
      switch (session.status) {
        case TokengineAuthStatus.signedIn:
          final name = session.displayName;
          if (name != null && name.trim().isNotEmpty) {
            user.setAccountName(name);
          }
        case TokengineAuthStatus.signedOut:
          user.clearAccountName();
        case TokengineAuthStatus.checking:
        case TokengineAuthStatus.authorizing:
        // The session is still resolving; keep the current name.
      }
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
