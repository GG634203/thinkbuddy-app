import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/remote/remote_devices_api.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/section_card.dart';
import '../../../theme/app_font_weights.dart';
import '../../../theme/app_semantic_colors.dart';
import '../controllers/remote_controller.dart';
import 'remote_device_palette.dart';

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

/// Merged device list: local paired rows × `GET /relay/devices` snapshot
/// (v2 §5.2 three-state table).
///
/// Shared by the bottom switch sheet and the full devices page.
class RemoteDeviceListView extends StatefulWidget {
  const RemoteDeviceListView({
    super.key,
    this.currentDeviceId,
    required this.onSelectDevice,
    required this.onSelectLocal,
    required this.onConnectDevice,
    required this.onManage,
    required this.onUnpair,
    this.showLocalOption = true,
    this.showManageButton = true,
    this.padding = const EdgeInsets.fromLTRB(16, 8, 16, 24),
  });

  /// Device the current conversation is bound to; null = local mode.
  final String? currentDeviceId;
  final void Function(String deviceId) onSelectDevice;

  /// One-tap connect for a discovered-but-unpaired computer.
  final void Function(String deviceId) onConnectDevice;
  final VoidCallback onSelectLocal;
  final VoidCallback onManage;
  final void Function(PairedDesktop desktop) onUnpair;
  final bool showLocalOption;
  final bool showManageButton;
  final EdgeInsets padding;

  @override
  State<RemoteDeviceListView> createState() => _RemoteDeviceListViewState();
}

class _RemoteDeviceListViewState extends State<RemoteDeviceListView> {
  @override
  void initState() {
    super.initState();
    // Opening the sheet / page is one of the three refresh triggers (§5.2).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final controller = context.read<RemoteController>();
      if (controller.session.activeDeviceId != null ||
          controller.desktops.isNotEmpty) {
        unawaited(controller.refreshDevices());
      } else {
        unawaited(controller.refreshDevices());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final availability = controller.devicesAvailability;
    final statusUnavailable =
        availability == RemoteDevicesAvailability.unavailable &&
        controller.desktops.isNotEmpty;

    final pairedIds = <String>{
      for (final desktop in controller.desktops) desktop.deviceId,
    };
    final discoverable = <RemoteDeviceSummary>[
      for (final summary in controller.discovered)
        if (!pairedIds.contains(summary.deviceId) && summary.remoteEnabled)
          summary,
    ];

    final children = <Widget>[];

    if (widget.showLocalOption) {
      children.add(
        SectionCard(
          child: _LocalRow(
            selected: widget.currentDeviceId == null,
            onTap: widget.onSelectLocal,
          ),
        ),
      );
      children.add(const SizedBox(height: 12));
    }

    if (statusUnavailable) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(
            l10n.remoteDevicesStatusUnavailable,
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
      );
    }

    if (controller.desktops.isEmpty && discoverable.isEmpty) {
      children.add(
        SectionCard(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 22),
            child: Column(
              children: [
                Icon(Lucide.Monitor, size: 30, color: cs.onSurfaceVariant),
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
                const SizedBox(height: 14),
                OutlinedButton.icon(
                  onPressed: controller.refreshDevices,
                  icon: const Icon(Lucide.RefreshCw, size: 16),
                  label: Text(l10n.remoteDeviceRefresh),
                ),
              ],
            ),
          ),
        ),
      );
    } else {
      if (controller.desktops.isNotEmpty) {
        children.add(
          SectionCard(
            dividers: true,
            children: [
              for (final desktop in controller.desktops)
                _buildPairedRow(
                  context,
                  controller,
                  desktop,
                  availability,
                ),
            ],
          ),
        );
      }
      if (discoverable.isNotEmpty) {
        children.add(const SizedBox(height: 14));
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 4),
            child: Text(
              l10n.remoteDeviceSheetTitle,
              style: TextStyle(
                fontSize: 12,
                fontWeight: AppFontWeights.semibold,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        );
        children.add(
          SectionCard(
            dividers: true,
            children: [
              for (final summary in discoverable)
                _DiscoveredRow(
                  summary: summary,
                  connecting: controller.connecting,
                  onConnect: () => widget.onConnectDevice(summary.deviceId),
                ),
            ],
          ),
        );
      }
    }

    if (controller.desktops.isNotEmpty) {
      children.add(const SizedBox(height: 12));
      children.add(
        Text(
          l10n.remoteUnpairHint,
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      );
    }

    if (widget.showManageButton) {
      children.add(const SizedBox(height: 14));
      children.add(
        Center(
          child: TextButton.icon(
            onPressed: widget.onManage,
            icon: Icon(Lucide.Monitor, size: 15),
            label: Text(
              l10n.remoteDeviceManage,
              style: TextStyle(fontWeight: AppFontWeights.semibold),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  Widget _buildPairedRow(
    BuildContext context,
    RemoteController controller,
    PairedDesktop desktop,
    RemoteDevicesAvailability availability,
  ) {
    final summary = controller.discoveredFor(desktop.deviceId);
    final disabled =
        (summary != null && !summary.remoteEnabled) ||
        controller.isRemoteDisabledFor(desktop.deviceId);
    if (disabled) {
      return _DisabledRow(desktop: desktop);
    }
    final presence = remoteDevicePresenceOf(desktop, availability);
    final snapshotSeen = summary?.lastSeenAt;
    final localSeen = desktop.lastSeenAt;
    DateTime? lastSeen;
    if (snapshotSeen != null && localSeen != null) {
      lastSeen = snapshotSeen.isAfter(localSeen) ? snapshotSeen : localSeen;
    } else {
      lastSeen = snapshotSeen ?? localSeen;
    }
    return _DesktopRow(
      desktop: desktop,
      presence: presence,
      lastSeen: lastSeen,
      isCurrent: widget.currentDeviceId == desktop.deviceId,
      isRevoked: controller.isRepairing(desktop.deviceId),
      onTap: () => widget.onSelectDevice(desktop.deviceId),
      onLongPress: () => widget.onUnpair(desktop),
    );
  }
}

class _LocalRow extends StatelessWidget {
  const _LocalRow({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        child: Row(
          children: [
            Icon(Lucide.Smartphone, size: 20, color: cs.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                l10n.remoteDeviceLocal,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: AppFontWeights.semibold,
                ),
              ),
            ),
            if (selected)
              Icon(Lucide.Check, size: 18, color: cs.primary),
          ],
        ),
      ),
    );
  }
}

class _DisabledRow extends StatelessWidget {
  const _DisabledRow({required this.desktop});

  final PairedDesktop desktop;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final palette = RemoteDevicePalette.of(context);
    return Opacity(
      opacity: 0.5,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        child: Row(
          children: [
            Icon(Lucide.Monitor, size: 20, color: cs.onSurfaceVariant),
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
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      RemoteStatusDot(
                        color: palette.offlineDot,
                        size: 7,
                        hollow: true,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          l10n.remoteDeviceDisabledNote,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DiscoveredRow extends StatelessWidget {
  const _DiscoveredRow({
    required this.summary,
    required this.connecting,
    required this.onConnect,
  });

  final RemoteDeviceSummary summary;
  final bool connecting;
  final VoidCallback onConnect;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final palette = RemoteDevicePalette.of(context);
    final online = summary.online;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Icon(Lucide.Monitor, size: 20, color: cs.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  summary.name.isEmpty ? summary.deviceId : summary.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: AppFontWeights.semibold,
                  ),
                ),
                const SizedBox(height: 2),
                Row(
                  children: [
                    RemoteStatusDot(
                      color: online ? palette.onlineDot : palette.offlineDot,
                      size: 7,
                      hollow: !online,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      online
                          ? l10n.remoteDeviceOnline
                          : l10n.remoteDeviceOffline,
                      style: TextStyle(
                        fontSize: 12,
                        color: online
                            ? palette.onlineText
                            : palette.offlineText,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: connecting ? null : onConnect,
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 34),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              visualDensity: VisualDensity.compact,
            ),
            child: Text(l10n.remoteDeviceConnect),
          ),
        ],
      ),
    );
  }
}

class _DesktopRow extends StatelessWidget {
  const _DesktopRow({
    required this.desktop,
    required this.presence,
    required this.lastSeen,
    required this.isCurrent,
    required this.isRevoked,
    required this.onTap,
    required this.onLongPress,
  });

  final PairedDesktop desktop;
  final RemoteDevicePresence presence;
  final DateTime? lastSeen;
  final bool isCurrent;
  final bool isRevoked;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final palette = RemoteDevicePalette.of(context);
    final statusLabel = switch (presence) {
      RemoteDevicePresence.online => l10n.remoteDeviceOnline,
      RemoteDevicePresence.offline => l10n.remoteDeviceOffline,
      RemoteDevicePresence.unknown => l10n.remoteDeviceUnknown,
    };
    final statusColor = switch (presence) {
      RemoteDevicePresence.online => palette.onlineText,
      RemoteDevicePresence.offline => palette.offlineText,
      RemoteDevicePresence.unknown => palette.offlineText,
    };
    final dotColor = switch (presence) {
      RemoteDevicePresence.online => palette.onlineDot,
      RemoteDevicePresence.offline => palette.offlineDot,
      RemoteDevicePresence.unknown => palette.offlineDot,
    };
    final showLastSeen =
        presence != RemoteDevicePresence.online && lastSeen != null;
    final subtitle = showLastSeen
        ? '$statusLabel · ${l10n.remoteDeviceLastSeen(formatRemoteLastSeen(lastSeen!))}'
        : statusLabel;

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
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
                        color: dotColor,
                        onColor: dotColor,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          subtitle,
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
            if (isCurrent)
              Icon(Lucide.Check, size: 18, color: cs.primary)
            else
              Icon(Lucide.ChevronRight, size: 18, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

/// `yyyy-MM-dd HH:mm` in local time (locale-neutral, no relative wording).
String formatRemoteLastSeen(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}
