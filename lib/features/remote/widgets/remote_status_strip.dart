import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/services/remote/remote_session_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../theme/app_font_weights.dart';
import '../controllers/remote_controller.dart';
import 'remote_device_palette.dart';

/// Input hint for the remote conversation states (§6.1).
String? remoteInputHintFor(AppLocalizations l10n, RemoteViewState state) {
  switch (state) {
    case RemoteViewState.connecting:
      return l10n.remoteStateConnectingHint;
    case RemoteViewState.offline:
      return l10n.remoteStateOfflineHint;
    case RemoteViewState.reconnecting:
      return l10n.remoteStateReconnectingHint;
    case RemoteViewState.failed:
      return l10n.remoteStateFailedHint;
    case RemoteViewState.local:
    case RemoteViewState.online:
      return null;
  }
}

/// Connection status strip shown directly above the composer (v2 §6.1).
///
/// Returns [SizedBox.shrink] in local mode and while the computer is online —
/// "online does not occupy height". Every other state states the situation in
/// words and offers "重试连接" / "改用本机" where the table calls for them.
class RemoteStatusStrip extends StatelessWidget {
  const RemoteStatusStrip({
    super.key,
    this.deviceId,
    this.deviceName,
    this.onUseLocal,
    this.onRetry,
  });

  final String? deviceId;
  final String? deviceName;
  final Future<void> Function()? onUseLocal;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final session = controller.session;
    final state = remoteViewStateOf(session, deviceId: deviceId);
    if (state == RemoteViewState.local || state == RemoteViewState.online) {
      return const SizedBox.shrink();
    }
    final palette = RemoteDevicePalette.of(context);
    final name = (deviceName ?? '').isNotEmpty
        ? deviceName!
        : (deviceId == null
              ? '电脑'
              : (controller.desktopById(deviceId!)?.displayName ?? '电脑'));

    final String text;
    switch (state) {
      case RemoteViewState.connecting:
        text = l10n.remoteStateConnectingStrip(name);
      case RemoteViewState.offline:
        text = session.isRemoteDisabled
            ? RemoteSessionService.remoteDisabledMessage
            : l10n.remoteStateOfflineStrip(name);
      case RemoteViewState.reconnecting:
        text = l10n.remoteStateReconnectingStrip;
      case RemoteViewState.failed:
        text =
            '${l10n.remoteStatusFailed}：${remoteFailureReasonText(l10n, session)}';
      case RemoteViewState.local:
      case RemoteViewState.online:
        return const SizedBox.shrink();
    }

    final canRetry =
        state == RemoteViewState.offline ||
        state == RemoteViewState.reconnecting ||
        state == RemoteViewState.failed;
    final showUseLocal = onUseLocal != null;
    final color = palette.textFor(state);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 7, 8, 7),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        border: Border(
          top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5)),
        ),
      ),
      child: Row(
        children: [
          RemoteStatusDot(
            color: palette.dotFor(state),
            size: 8,
            hollow: state == RemoteViewState.offline,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                height: 1.3,
                color: color,
                fontWeight: AppFontWeights.medium,
              ),
            ),
          ),
          if (canRetry)
            TextButton(
              onPressed: () =>
                  unawaited((onRetry ?? controller.retry)()),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                l10n.remoteDeviceRetryConnect,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: AppFontWeights.semibold,
                ),
              ),
            ),
          if (showUseLocal)
            TextButton(
              onPressed: () => unawaited(onUseLocal!()),
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                l10n.remoteDeviceUseLocal,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: AppFontWeights.semibold,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
