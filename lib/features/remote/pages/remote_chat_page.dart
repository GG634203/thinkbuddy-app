import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/remote/relay_connection.dart';
import '../../../core/services/remote/remote_session_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import 'package:Kelivo/theme/app_font_weights.dart';
import 'package:Kelivo/theme/app_semantic_colors.dart';

import '../controllers/remote_controller.dart';
import 'remote_files_page.dart';
import 'remote_pairing_page.dart';

/// Banner line for the remote chat page, extracted so the precedence rules are
/// testable without a widget tree (M5-4 regression).
///
/// Order matters: a blocked connection and a revoked pairing outrank a generic
/// failure message, and `draining` is treated as "connected but the desktop is
/// offline" because `relay.presence{online:false}` moves the socket there
/// without closing it.
String? remoteChatBannerText(
  AppLocalizations l10n, {
  required bool isBlocked,
  required bool needsRepairing,
  required RemoteConnState state,
  required bool desktopOnline,
  required String? lastError,
}) {
  if (isBlocked) return l10n.remoteStatusBlocked;
  if (needsRepairing) return l10n.remoteStatusRepair;
  if (state == RemoteConnState.ready || state == RemoteConnState.draining) {
    return desktopOnline ? null : l10n.remoteDesktopOfflineBanner;
  }
  // Any other stop state keeps its own message (`4003`, `relay.error`, …):
  // it is already user-facing, and replacing it with a generic line would
  // throw away the only diagnostic the user can report.
  return lastError;
}

/// The remote conversation: one turn at a time on the paired PC.
///
/// The transcript is in memory (M1 stores the resume cursor, not the
/// conversation), so a process restart shows the tail of the running answer
/// from `last_seq + 1` — which is what the acceptance criterion asks for.
class RemoteChatPage extends StatefulWidget {
  const RemoteChatPage({super.key, required this.desktop});

  final PairedDesktop desktop;

  @override
  State<RemoteChatPage> createState() => _RemoteChatPageState();
}

class _RemoteChatPageState extends State<RemoteChatPage> {
  final TextEditingController _inputCtl = TextEditingController();
  final ScrollController _scrollCtl = ScrollController();
  RemoteController? _controller;
  int _lastMessageCount = 0;

  @override
  void initState() {
    super.initState();
    final controller = context.read<RemoteController>();
    _controller = controller;
    // A chat page opened straight from the ongoing notification never visits
    // the devices page, so `start()` has not run yet: without mirroring the
    // session here the page would render its first frame ("电脑离线" while
    // idle) and never rebuild when the socket connects. `start()` is
    // idempotent, so calling it on every entry is safe.
    controller.start();
    // Dial on entry: the devices page has no socket of its own.
    unawaited(controller.open(widget.desktop));
  }

  @override
  void dispose() {
    // One socket at a time; leaving the page must not keep a phone slot busy.
    unawaited(_controller?.closeSocket() ?? Future<void>.value());
    _inputCtl.dispose();
    _scrollCtl.dispose();
    super.dispose();
  }

  void _scrollToBottomSoon() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollCtl.hasClients) return;
      _scrollCtl.jumpTo(_scrollCtl.position.maxScrollExtent);
    });
  }

  Future<void> _openFiles() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => RemoteFilesPage(desktop: widget.desktop),
      ),
    );
  }

  /// Revoked pairing: send the user to the pairing form; when a computer is
  /// paired again the chat page immediately re-dials it.
  Future<void> _repairPairing() async {
    final controller = context.read<RemoteController>();
    final desktop = await Navigator.of(context).push<PairedDesktop>(
      MaterialPageRoute(builder: (_) => const RemotePairingPage()),
    );
    if (desktop == null || !mounted) return;
    await controller.open(desktop);
  }

  Future<void> _send() async {
    final text = _inputCtl.text;
    if (text.trim().isEmpty) return;
    final controller = context.read<RemoteController>();
    final accepted = await controller.send(text);
    if (!mounted) return;
    // Only clear when the frame actually left: a dropped message must stay
    // editable instead of vanishing into a disabled composer.
    if (accepted) _inputCtl.clear();
    _scrollToBottomSoon();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final controller = context.watch<RemoteController>();
    final session = controller.session;

    final messages = session.messages;
    if (messages.length != _lastMessageCount) {
      _lastMessageCount = messages.length;
      _scrollToBottomSoon();
    }
    final bannerText = _bannerText(l10n, session);
    final needsRepairing = session.needsRepairing;
    final retryable =
        session.isBlocked || session.state == RemoteConnState.failed;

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
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              widget.desktop.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              _statusLabel(l10n, session),
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ],
        ),
        actions: [
          // The single entry point to the file browser (M3): files belong to
          // one desktop, so it lives on that desktop's chat page.
          IosIconButton(
            icon: Lucide.FolderOpen,
            color: cs.onSurface,
            size: 22,
            tooltip: l10n.remoteFilesOpen,
            onTap: _openFiles,
          ),
          if (session.pod != null)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Center(
                child: Text(
                  '${l10n.remoteRelayNode}: ${session.pod}',
                  style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          if (bannerText != null)
            _Banner(
              text: bannerText,
              onRetry: needsRepairing
                  ? _repairPairing
                  : retryable
                  ? controller.retry
                  : null,
              retryLabel: needsRepairing
                  ? l10n.remoteRepairAction
                  : l10n.remoteRetry,
              tone: session.isBlocked || needsRepairing
                  ? _BannerTone.warning
                  : _BannerTone.error,
            ),
          Expanded(
            child: messages.isEmpty
                ? _EmptyChat(text: l10n.remoteChatEmptyTitle)
                : ListView.builder(
                    controller: _scrollCtl,
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                    itemCount: messages.length,
                    itemBuilder: (context, index) =>
                        _Bubble(message: messages[index]),
                  ),
          ),
          _Composer(
            controller: _inputCtl,
            hint: l10n.remoteChatInputHint,
            enabled: session.canSend,
            turnInFlight:
                !session.canSend && session.state == RemoteConnState.ready,
            onSend: _send,
            onCancel: controller.cancelTurn,
            cancelLabel: l10n.remoteChatCancel,
          ),
        ],
      ),
    );
  }

  String _statusLabel(AppLocalizations l10n, RemoteSessionService session) {
    if (session.isBlocked) return l10n.remoteStatusBlocked;
    if (session.needsRepairing) return l10n.remoteStatusRepair;
    return switch (session.state) {
      RemoteConnState.ready =>
        session.desktopOnline
            ? l10n.remoteStatusReady
            : l10n.remoteStatusOffline,
      RemoteConnState.draining => l10n.remoteStatusOffline,
      RemoteConnState.backoff => l10n.remoteStatusRetrying,
      RemoteConnState.failed => l10n.remoteStatusFailed,
      RemoteConnState.idle => l10n.remoteStatusOffline,
      _ => l10n.remoteStatusConnecting,
    };
  }

  String? _bannerText(AppLocalizations l10n, RemoteSessionService session) =>
      remoteChatBannerText(
        l10n,
        isBlocked: session.isBlocked,
        needsRepairing: session.needsRepairing,
        state: session.state,
        desktopOnline: session.desktopOnline,
        lastError: session.lastError,
      );
}

class _Bubble extends StatelessWidget {
  const _Bubble({required this.message});

  final RemoteChatMessage message;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final fromUser = message.fromUser;
    final background = message.isError
        ? cs.errorContainer
        : fromUser
        ? cs.primaryContainer
        : colors.surfaceCardFill;
    final foreground = message.isError
        ? cs.onErrorContainer
        : fromUser
        ? cs.onPrimaryContainer
        : cs.onSurface;

    return Align(
      alignment: fromUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.82,
        ),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: colors.hairline),
        ),
        child: Text(
          // A streaming answer gets a caret so "one character at a time" is
          // visible even when a token arrives as a whole word.
          message.streaming ? '${message.text}▍' : message.text,
          style: TextStyle(fontSize: 15, height: 1.4, color: foreground),
        ),
      ),
    );
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Lucide.Monitor, size: 30, color: cs.onSurfaceVariant),
          const SizedBox(height: 10),
          Text(
            text,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

enum _BannerTone { warning, error }

class _Banner extends StatelessWidget {
  const _Banner({
    required this.text,
    required this.tone,
    this.onRetry,
    this.retryLabel,
  });

  final String text;
  final _BannerTone tone;
  final Future<void> Function()? onRetry;
  final String? retryLabel;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final background = tone == _BannerTone.warning
        ? colors.warningContainer
        : cs.errorContainer;
    final foreground = tone == _BannerTone.warning
        ? colors.onWarningContainer
        : cs.onErrorContainer;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      color: background,
      child: Row(
        children: [
          Icon(Lucide.CircleAlert, size: 15, color: foreground),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 12, height: 1.35, color: foreground),
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: () => onRetry!(),
              child: Text(
                retryLabel ?? 'retry',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: AppFontWeights.semibold,
                  color: foreground,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Composer extends StatefulWidget {
  const _Composer({
    required this.controller,
    required this.hint,
    required this.enabled,
    required this.turnInFlight,
    required this.onSend,
    required this.onCancel,
    required this.cancelLabel,
  });

  final TextEditingController controller;
  final String hint;
  final bool enabled;
  final bool turnInFlight;
  final Future<void> Function() onSend;
  final Future<void> Function() onCancel;
  final String cancelLabel;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        decoration: BoxDecoration(
          color: colors.surfaceCardFill,
          border: Border(top: BorderSide(color: colors.hairline)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              // Typing stays possible while the socket is not ready: the text
              // is the user's, and only sending needs a live connection.
              child: TextField(
                controller: widget.controller,
                minLines: 1,
                maxLines: 5,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => widget.enabled ? widget.onSend() : null,
                decoration: InputDecoration(
                  hintText: widget.hint,
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (widget.turnInFlight)
              IconButton.filledTonal(
                onPressed: () => widget.onCancel(),
                tooltip: widget.cancelLabel,
                icon: Icon(Lucide.CircleStop, size: 20, color: cs.onSurface),
              )
            else
              IconButton.filled(
                onPressed: widget.enabled ? () => widget.onSend() : null,
                icon: const Icon(Lucide.ArrowUp, size: 20),
              ),
          ],
        ),
      ),
    );
  }
}
