import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/auth/tokengine_auth_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tile_button.dart';
import '../../../shared/widgets/section_card.dart';

/// ThinkBuddy account screen: phone, balance, plan and sign out.
class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) TokengineSession.instance.refreshProfile();
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final session = context.watch<TokengineSession>();
    final cs = Theme.of(context).colorScheme;
    final profile = session.profile;
    final plan = profile?.plan;
    final balance = profile?.balance;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.accountPageTitle)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          SectionCard(
            children: [
              _InfoRow(
                label: l10n.accountPhoneLabel,
                value: profile?.phone ?? session.accountLabel ?? '—',
              ),
              _InfoRow(
                label: l10n.accountBalanceLabel,
                value: balance != null
                    ? '¥${balance.toStringAsFixed(2)}'
                    : (session.profileLoading
                          ? '…'
                          : l10n.accountBalanceUnavailable),
              ),
              if (plan != null && plan.isNotEmpty)
                _InfoRow(label: l10n.accountPlanLabel, value: plan),
            ],
          ),
          const SizedBox(height: 20),
          IosTileButton(
            icon: Lucide.Power,
            label: l10n.accountSignOut,
            backgroundColor: cs.error.withValues(alpha: 0.12),
            onTap: () => _confirmSignOut(context, l10n),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmSignOut(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.accountSignOutConfirmTitle),
        content: Text(l10n.accountSignOutConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.signInCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.accountSignOut),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await TokengineSession.instance.signOut();
    if (!context.mounted) return;
    Navigator.of(context).maybePop();
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 15, color: cs.onSurface),
            ),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(fontSize: 15, color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
