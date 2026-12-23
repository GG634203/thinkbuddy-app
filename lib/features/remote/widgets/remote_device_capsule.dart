import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../theme/app_font_weights.dart';
import '../controllers/remote_controller.dart';
import 'remote_device_palette.dart';

/// Top-bar device capsule (v2 §6.3).
///
/// Shows which execution target the current conversation is bound to and, for
/// a remote target, a status dot **plus** its text label (color alone is never
/// the only signal). Tapping opens the device switch sheet.
class RemoteDeviceCapsule extends StatelessWidget {
  const RemoteDeviceCapsule({
    super.key,
    this.deviceId,
    this.deviceName,
    this.onTap,
    this.showChevron = true,
  });

  /// Null = local mode ("本机对话").
  final String? deviceId;
  final String? deviceName;
  final VoidCallback? onTap;
  final bool showChevron;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final session = controller.session;
    final state = remoteViewStateOf(session, deviceId: deviceId);
    final palette = RemoteDevicePalette.of(context);
    final isLocal = state == RemoteViewState.local;
    final name = (deviceName ?? '').isNotEmpty
        ? deviceName!
        : (deviceId == null
              ? ''
              : (controller.desktopById(deviceId!)?.displayName ?? '电脑'));

    final String statusText;
    switch (state) {
      case RemoteViewState.local:
        statusText = '';
      case RemoteViewState.online:
        statusText = l10n.remoteDeviceOnline;
      case RemoteViewState.offline:
        statusText = l10n.remoteDeviceOffline;
      case RemoteViewState.connecting:
      case RemoteViewState.reconnecting:
        statusText = l10n.remoteDeviceConnecting;
      case RemoteViewState.failed:
        statusText = l10n.remoteStatusFailed;
    }
    final dotColor = palette.dotFor(state);
    final textColor = palette.textFor(state);
    final isOffline = state == RemoteViewState.offline;
    final isError = state == RemoteViewState.failed;

    final pill = Container(
      constraints: const BoxConstraints(maxWidth: 210),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isLocal ? Lucide.Smartphone : Lucide.Monitor,
            size: 14,
            color: isError
                ? palette.errorText
                : (isLocal ? cs.onSurfaceVariant : cs.onSurface),
          ),
          const SizedBox(width: 5),
          if (isLocal)
            Text(
              l10n.remoteDeviceLocal,
              style: TextStyle(
                fontSize: 12,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurface,
              ),
            )
          else ...[
            Flexible(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: AppFontWeights.semibold,
                  color: isError ? palette.errorText : cs.onSurface,
                ),
              ),
            ),
            const SizedBox(width: 6),
            if (isError)
              Icon(Lucide.CircleAlert, size: 11, color: dotColor)
            else
              RemoteStatusDot(
                color: dotColor,
                size: 7,
                hollow: isOffline,
              ),
            const SizedBox(width: 3),
            Text(
              statusText,
              style: TextStyle(
                fontSize: 11,
                fontWeight: AppFontWeights.medium,
                color: textColor,
              ),
            ),
          ],
          if (showChevron) ...[
            const SizedBox(width: 2),
            Icon(Lucide.ChevronDown, size: 13, color: cs.onSurfaceVariant),
          ],
        ],
      ),
    );

    return Semantics(
      button: true,
      label: isLocal ? l10n.remoteDeviceLocal : '$name $statusText',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: pill,
        ),
      ),
    );
  }
}
