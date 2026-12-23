import 'package:flutter/material.dart';

import '../../../core/services/remote/relay_connection.dart';
import '../../../core/services/remote/remote_session_service.dart';
import '../../../l10n/app_localizations.dart';

/// The six UI states of v2 §6.1 (the authoritative table).
enum RemoteViewState { local, connecting, online, offline, reconnecting, failed }

/// Maps the connection state machine onto [RemoteViewState].
///
/// [bound] is false (or [deviceId] null) for a conversation without a
/// `remote.deviceId` extra: that is the local mode, row 1 of the table.
RemoteViewState remoteViewStateOf(
  RemoteSessionService session, {
  String? deviceId,
  bool bound = true,
}) {
  if (!bound || deviceId == null) return RemoteViewState.local;
  if (session.isBlocked || session.needsRepairing) {
    return RemoteViewState.failed;
  }
  switch (session.state) {
    case RemoteConnState.ready:
      return session.desktopOnline
          ? RemoteViewState.online
          : RemoteViewState.offline;
    case RemoteConnState.draining:
      return RemoteViewState.offline;
    case RemoteConnState.backoff:
      return RemoteViewState.reconnecting;
    case RemoteConnState.failed:
      return RemoteViewState.failed;
    case RemoteConnState.blocked:
      return RemoteViewState.failed;
    case RemoteConnState.idle:
      if (session.isRemoteDisabled) return RemoteViewState.failed;
      final error = session.lastError;
      if (error != null && error.isNotEmpty) return RemoteViewState.failed;
      return RemoteViewState.connecting;
    case RemoteConnState.resolvingTicket:
    case RemoteConnState.dialing:
    case RemoteConnState.transportOpen:
      return RemoteViewState.connecting;
  }
}

/// One sentence explaining why the connection is in the failed state.
String remoteFailureReasonText(
  AppLocalizations l10n,
  RemoteSessionService session,
) {
  if (session.isRemoteDisabled) return RemoteSessionService.remoteDisabledMessage;
  if (session.needsRepairing) return RemoteSessionService.repairMessage;
  if (session.isBlocked) return l10n.remoteStatusBlocked;
  final error = session.lastError;
  if (error != null && error.isNotEmpty) return error;
  return l10n.remoteStatusFailed;
}

/// Status colors for the capsule / status strip (v2 §6.2).
///
/// Light and dark use different text shades so the label stays readable; the
/// dot colors stay the same. Pages never hardcode a hex value.
class RemoteDevicePalette {
  const RemoteDevicePalette({
    required this.onlineDot,
    required this.onlineText,
    required this.connectingDot,
    required this.connectingText,
    required this.offlineDot,
    required this.offlineText,
    required this.errorDot,
    required this.errorText,
  });

  final Color onlineDot;
  final Color onlineText;
  final Color connectingDot;
  final Color connectingText;
  final Color offlineDot;
  final Color offlineText;
  final Color errorDot;
  final Color errorText;

  static RemoteDevicePalette of(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return dark
        ? const RemoteDevicePalette(
            onlineDot: Color(0xFF22C55E),
            onlineText: Color(0xFF4ADE80),
            connectingDot: Color(0xFFF59E0B),
            connectingText: Color(0xFFFBBF24),
            offlineDot: Color(0xFF9CA3AF),
            offlineText: Color(0xFF9CA3AF),
            errorDot: Color(0xFFEF4444),
            errorText: Color(0xFFF87171),
          )
        : const RemoteDevicePalette(
            onlineDot: Color(0xFF22C55E),
            onlineText: Color(0xFF15803D),
            connectingDot: Color(0xFFF59E0B),
            connectingText: Color(0xFFB45309),
            offlineDot: Color(0xFF9CA3AF),
            offlineText: Color(0xFF6B7280),
            errorDot: Color(0xFFEF4444),
            errorText: Color(0xFFB91C1C),
          );
  }

  Color dotFor(RemoteViewState state) => switch (state) {
    RemoteViewState.online => onlineDot,
    RemoteViewState.connecting || RemoteViewState.reconnecting =>
      connectingDot,
    RemoteViewState.offline => offlineDot,
    RemoteViewState.failed => errorDot,
    RemoteViewState.local => offlineDot,
  };

  Color textFor(RemoteViewState state) => switch (state) {
    RemoteViewState.online => onlineText,
    RemoteViewState.connecting || RemoteViewState.reconnecting =>
      connectingText,
    RemoteViewState.offline => offlineText,
    RemoteViewState.failed => errorText,
    RemoteViewState.local => offlineText,
  };
}

/// Small filled status dot. Always paired with a text label by the caller.
class RemoteStatusDot extends StatelessWidget {
  const RemoteStatusDot({
    super.key,
    required this.color,
    this.size = 8,
    this.hollow = false,
  });

  final Color color;
  final double size;
  final bool hollow;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: hollow ? Colors.transparent : color,
        border: hollow ? Border.all(color: color, width: 1.5) : null,
      ),
    );
  }
}
