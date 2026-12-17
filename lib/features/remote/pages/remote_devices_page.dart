import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/auth/tokengine_auth_service.dart';
import '../../../core/services/remote/remote_devices_api.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/section_card.dart';
import 'package:Kelivo/theme/app_semantic_colors.dart';
import 'package:Kelivo/theme/app_font_weights.dart';

import '../controllers/remote_controller.dart';
import 'remote_chat_page.dart';
import 'remote_pairing_page.dart';

/// "Remote computer": the computers this phone has paired with.
///
/// The rows come from Drift (so the list renders in airplane mode); `GET
/// /relay/devices` only refreshes `online` / `name` / `platform` on rows that
/// already exist. Pull down to refresh the presence snapshot.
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
    final controller = context.read<RemoteController>();
    controller.start();
    // Local rows paint first; the snapshot refines columns afterwards.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(controller.refreshDevices());
    });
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
    unawaited(controller.refreshDevices());
  }

  Future<void> _openDesktop(PairedDesktop desktop) async {
    if (!mounted) return;
    // Tap = switchDevice: closes the previous /ws/phone and waits for it to
    // end before dialling this desktop (the chat page repeats the same call,
    // which is deduplicated while it is in flight).
    unawaited(context.read<RemoteController>().switchDevice(desktop.deviceId));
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
    final statusUnavailable =
        signedIn &&
        controller.devicesAvailability == RemoteDevicesAvailability.unavailable;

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
      body: RefreshIndicator(
        onRefresh: controller.refreshDevices,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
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
            if (statusUnavailable)
              _Notice(
                icon: Lucide.BadgeInfo,
                text: l10n.remoteDevicesStatusUnavailable,
                tone: _NoticeTone.info,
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
                      presence: remoteDevicePresenceOf(
                        desktop,
                        controller.devicesAvailability,
                      ),
                      isCurrent: controller.isCurrentDesktop(desktop.deviceId),
                      // A revoked pairing cannot connect; tapping re-opens the
                      // pairing form instead of a dead chat page.
                      isRevoked: controller.isRepairing(desktop.deviceId),
                      onTap: controller.isRepairing(desktop.deviceId)
                          ? _addDesktop
                          : () => _openDesktop(desktop),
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
      ),
    );
  }
}

/// Three-state presence shown on a paired-computer row.
enum RemoteDevicePresence { online, offline, unknown }

/// Derives the row presence from the stored snapshot and whether the last
/// `/relay/devices` refresh succeeded.
///
/// The contract is "available snapshot wins": when the server answered, an
/// `online:false` row is genuinely offline even if this phone never observed a
/// `relay.presence` frame for it (`lastSeenAt` is null). "Unknown" is reserved
/// for rows where no fresh snapshot is available and no local observation
/// exists either; if the snapshot failed but a previous `lastSeenAt` was
/// recorded locally, the row still counts as offline. A stale `online:true`
/// stays online while the banner explains that status is unavailable.
RemoteDevicePresence remoteDevicePresenceOf(
  PairedDesktop desktop,
  RemoteDevicesAvailability availability,
) {
  if (desktop.online) return RemoteDevicePresence.online;
  if (availability == RemoteDevicesAvailability.available) {
    return RemoteDevicePresence.offline;
  }
  return desktop.lastSeenAt == null
      ? RemoteDevicePresence.unknown
      : RemoteDevicePresence.offline;
}

class _DesktopRow extends StatelessWidget {
  const _DesktopRow({
    required this.desktop,
    required this.presence,
    required this.isCurrent,
    required this.isRevoked,
    required this.onTap,
    required this.onLongPress,
  });

  final PairedDesktop desktop;
  final RemoteDevicePresence presence;
  final bool isCurrent;
  final bool isRevoked;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final statusLabel = switch (presence) {
      RemoteDevicePresence.online => l10n.remoteDeviceOnline,
      RemoteDevicePresence.offline => l10n.remoteDeviceOffline,
      RemoteDevicePresence.unknown => l10n.remoteDeviceUnknown,
    };
    final statusColor = switch (presence) {
      RemoteDevicePresence.online => colors.success,
      RemoteDevicePresence.offline => cs.onSurfaceVariant,
      RemoteDevicePresence.unknown => cs.onSurfaceVariant,
    };
    final dimmed = presence == RemoteDevicePresence.offline;

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Opacity(
        opacity: dimmed ? 0.55 : 1,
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
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            desktop.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: AppFontWeights.semibold,
                            ),
                          ),
                        ),
                        if (isCurrent) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: cs.primaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              l10n.remoteDeviceCurrent,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: AppFontWeights.semibold,
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                          ),
                        ],
                        if (isRevoked) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: colors.warningContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              l10n.remoteDesktopRevokedBadge,
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: AppFontWeights.semibold,
                                color: colors.onWarningContainer,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        RemoteDevicePresenceMark(
                          presence: presence,
                          color: statusColor,
                          onColor: presence == RemoteDevicePresence.online
                              ? colors.success
                              : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            '$statusLabel · ${desktop.deviceId}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: statusColor),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Icon(Lucide.ChevronRight, size: 18, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

/// Green dot = online, grey dot = offline, circled `?` = never observed.
class RemoteDevicePresenceMark extends StatelessWidget {
  const RemoteDevicePresenceMark({
    super.key,
    required this.presence,
    required this.color,
    required this.onColor,
  });

  final RemoteDevicePresence presence;
  final Color color;
  final Color onColor;

  @override
  Widget build(BuildContext context) {
    if (presence == RemoteDevicePresence.unknown) {
      return Container(
        width: 13,
        height: 13,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color.withValues(alpha: 0.6)),
        ),
        child: Text(
          '?',
          style: TextStyle(
            fontSize: 9,
            height: 1,
            fontWeight: AppFontWeights.semibold,
            color: color,
          ),
        ),
      );
    }
    return Container(
      width: presence == RemoteDevicePresence.online ? 9 : 8,
      height: presence == RemoteDevicePresence.online ? 9 : 8,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: presence == RemoteDevicePresence.online
            ? onColor
            : onColor.withValues(alpha: 0.45),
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
