import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/services/chat/chat_service.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/widgets/snackbar.dart';
import 'controllers/remote_controller.dart';
import 'pages/remote_chat_page.dart';

/// Switches to [deviceId] in a brand-new remote conversation and opens it.
///
/// The switch itself (`switchTo`) creates the local conversation + system
/// message and dials the socket; navigation happens afterwards so a failed
/// switch still lands on the chat page in its failure state.
/// [replace] is true when the sheet was opened from an existing remote chat
/// page: the old conversation page is replaced so "back" returns to Home
/// instead of a page still bound to the previous device.
Future<void> openRemoteDeviceConversation(
  BuildContext context,
  String deviceId, {
  bool replace = false,
}) async {
  final controller = context.read<RemoteController>();
  final conversationId = await controller.switchTo(deviceId);
  if (!context.mounted) return;
  final navigator = Navigator.of(context);
  Future<void> open(Widget page) async {
    final route = MaterialPageRoute<void>(builder: (_) => page);
    if (replace) {
      await navigator.pushReplacement(route);
    } else {
      await navigator.push(route);
    }
  }

  if (conversationId != null) {
    await open(RemoteChatPage(conversationId: conversationId));
    return;
  }
  // No conversation store wired (tests/legacy): fall back to device scope.
  final desktop = controller.desktopById(deviceId);
  if (!context.mounted || desktop == null) return;
  await open(RemoteChatPage(desktop: desktop));
}

/// One-tap connect then open the new conversation.
Future<void> connectAndOpenRemoteDevice(
  BuildContext context,
  String deviceId, {
  bool replace = false,
}) async {
  final controller = context.read<RemoteController>();
  final l10n = AppLocalizations.of(context);
  final desktop = await controller.connectToDevice(deviceId);
  if (!context.mounted) return;
  if (desktop == null) {
    final message = controller.connectError ?? l10n?.remoteStatusFailed ?? '';
    if (message.isNotEmpty) {
      showAppSnackBar(context, message: message, type: NotificationType.error);
    }
    return;
  }
  await openRemoteDeviceConversation(context, deviceId, replace: replace);
}

/// 「改用本机」: open a fresh local conversation, return to Home, and confirm
/// with a one-off SnackBar (the local conversation is never given a system
/// row — §4.3 / 拍板 B).
Future<void> switchToLocalConversation(BuildContext context) async {
  final l10n = AppLocalizations.of(context);
  try {
    final chatService = context.read<ChatService>();
    await chatService.createConversation();
  } on Object {
    // No ChatService in the tree (or creation failed): still leave remote
    // mode, Home already holds the last local conversation.
  }
  if (!context.mounted) return;
  Navigator.of(context).popUntil((route) => route.isFirst);
  if (l10n != null) {
    showAppSnackBar(
      context,
      message: l10n.remoteSwitchedToLocal,
      type: NotificationType.info,
    );
  }
}
