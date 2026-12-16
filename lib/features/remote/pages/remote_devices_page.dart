import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/auth/tokengine_auth_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/section_card.dart';
import 'package:Kelivo/theme/app_semantic_colors.dart';
import 'package:Kelivo/theme/app_font_weights.dart';

import '../controllers/remote_controller.dart';
import 'remote_chat_page.dart';
import 'remote_pairing_page.dart';

/// "Remote computer": the list of paired PCs.
///
/// Reads Drift only — there is no `GET /relay/devices` in M1, and the list has
/// to render in airplane mode anyway.
class RemoteDevicesPage extends StatefulWidget {
  const RemoteDevicesPage({super.key});

  @override
  State<RemoteDevicesPage> createState() => _RemoteDevicesPageState();
}

class _RemoteDevicesPageState extends State<RemoteDevicesPage> {
  @override
  void initState() {
    super.initState();
    // Safe before the first frame: `start` only wires streams.
    context.read<RemoteController>().start();
  }

  Future<void> _addDesktop() async {
    final controller = context.read<RemoteController>();
    final desktop = await Navigator.of(context).push<PairedDesktop>(
      MaterialPageRoute(builder: (_) => const RemotePairingPage()),
    );
    if (!mounted || desktop == null) return;
    // Pairing just succeeded; going straight into the chat is what makes the
    // acceptance flow ("pair, tap, send hi") a single pass.
    await _openDesktop(desktop);
    await controller.session.refreshDesktops();
  }

  Future<void> _openDesktop(PairedDesktop desktop) async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => RemoteChatPage(desktop: desktop)),
    );
  }

  Future<void> _confirmUnpair(PairedDesktop desktop) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.remoteUnpairConfirm),
        content: Text(desktop.displayName),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.remoteCancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.remoteUnpair),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await context.read<RemoteController>().unpair(desktop.deviceId);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final signedIn =
        TokengineSession.instance.credentials?.accessToken.isNotEmpty ?? false;

    return Scaffold(
      appBar: AppBar(
        leading: Tooltip(
          message: l10n.settingsPageBackButton,
          child: IosIconButton(
            icon: Lucide.ArrowLeft,
            color: cs.onSurface,
            size: 22,
            onTap: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Text(l10n.remoteTitle),
        actions: [
          IosIconButton(
            icon: Lucide.Plus,
            color: cs.onSurface,
            size: 22,
            tooltip: l10n.remoteAddDesktop,
            onTap: _addDesktop,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          Text(
            l10n.remoteSectionSubtitle,
            style: TextStyle(
              fontSize: 13,
              height: 1.35,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          if (!signedIn)
            _Notice(
              icon: Lucide.BadgeInfo,
              text: l10n.remoteSignInRequired,
              tone: _NoticeTone.warning,
            ),
          if (controller.desktops.isEmpty)
            _EmptyState(onAdd: _addDesktop)
          else
            SectionCard(
              dividers: true,
              children: [
                for (final desktop in controller.desktops)
                  _DesktopRow(
                    desktop: desktop,
                    onTap: () => _openDesktop(desktop),
                    onLongPress: () => _confirmUnpair(desktop),
                  ),
              ],
            ),
          if (controller.desktops.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              l10n.remoteUnpairHint,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }
}

class _DesktopRow extends StatelessWidget {
  const _DesktopRow({
    required this.desktop,
    required this.onTap,
    required this.onLongPress,
  });

  final PairedDesktop desktop;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        child: Row(
          children: [
            Icon(Lucide.Monitor, size: 20, color: cs.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    desktop.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: AppFontWeights.semibold,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    desktop.deviceId,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            Icon(Lucide.ChevronRight, size: 18, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAdd});

  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return SectionCard(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: Column(
          children: [
            Icon(Lucide.Monitor, size: 32, color: cs.onSurfaceVariant),
            const SizedBox(height: 10),
            Text(
              l10n.remoteDevicesEmptyTitle,
              style: TextStyle(
                fontSize: 15,
                fontWeight: AppFontWeights.semibold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              l10n.remoteDevicesEmptyBody,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                height: 1.4,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onAdd,
              icon: Icon(Lucide.Plus, size: 18),
              label: Text(l10n.remoteAddDesktop),
            ),
          ],
        ),
      ),
    );
  }
}

enum _NoticeTone { info, warning, error }

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text, required this.tone});

  final IconData icon;
  final String text;
  final _NoticeTone tone;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final foreground = switch (tone) {
      _NoticeTone.info => cs.onSurface,
      _NoticeTone.warning => colors.onWarningContainer,
      _NoticeTone.error => cs.onErrorContainer,
    };
    final background = switch (tone) {
      _NoticeTone.info => colors.surfaceCardFill,
      _NoticeTone.warning => colors.warningContainer,
      _NoticeTone.error => cs.errorContainer,
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.hairline),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: foreground),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 13, height: 1.35, color: foreground),
            ),
          ),
        ],
      ),
    );
  }
}
