import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/remote/file_tunnel_client.dart';
import '../../../core/services/remote/relay_connection.dart';
import '../../../core/services/remote/remote_session_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/markdown/markdown_with_code_highlight.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../shared/widgets/snackbar.dart';
import 'package:Kelivo/theme/app_font_weights.dart';
import 'package:Kelivo/theme/app_semantic_colors.dart';

import '../controllers/remote_controller.dart';
import '../remote_file_download.dart';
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

  /// User-chosen fold state of each bubble's process section, by message id.
  /// Kept here (not in the bubble) so streaming rebuilds cannot reset it.
  final Map<String, bool> _processExpanded = <String, bool>{};

  /// Per-attachment download state, keyed by `messageId|attachment.key`.
  final Map<String, _AttachmentDownload> _downloads =
      <String, _AttachmentDownload>{};

  /// Tunnel clients of downloads still running, disposed on page leave.
  final Set<RemoteFileTunnelClient> _downloadClients =
      <RemoteFileTunnelClient>{};
  bool _disposed = false;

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
    _disposed = true;
    // Leaving the page aborts any attachment download still in flight: the
    // client's dispose closes the HTTP connection, the awaiting download
    // fails with `cancelled`, and its handler sees `_disposed` and stays quiet.
    for (final client in List<RemoteFileTunnelClient>.of(_downloadClients)) {
      unawaited(client.dispose());
    }
    _downloadClients.clear();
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

  void _toggleProcess(String messageId) {
    setState(() {
      _processExpanded[messageId] = !(_processExpanded[messageId] ?? false);
    });
  }

  String _downloadKey(String messageId, RemoteChatAttachment attachment) =>
      '$messageId|${attachment.key}';

  /// Downloads one generated file to `remote_downloads/<deviceId>/<name>`.
  ///
  /// Each attempt gets its own short-lived tunnel client (see
  /// [RemoteSessionService.createFileClient]) so it never interferes with the
  /// files page's client. A retry after a partial failure reuses the same
  /// target path after deleting the residue, instead of piling up ` (1)`
  /// copies of a half-written file.
  Future<void> _downloadAttachment(
    String messageId,
    RemoteChatAttachment attachment,
  ) async {
    final key = _downloadKey(messageId, attachment);
    final current = _downloads[key];
    if (_disposed || current?.phase == _AttachmentPhase.running) return;
    final virtualPath = attachment.virtualPath;
    if (virtualPath == null) return;
    final session = context.read<RemoteController>().session;
    final deviceId = widget.desktop.deviceId;
    final expectedTotal = attachment.sizeBytes > 0
        ? attachment.sizeBytes
        : null;
    setState(() {
      _downloads[key] = _AttachmentDownload(
        phase: _AttachmentPhase.running,
        total: expectedTotal,
      );
    });

    RemoteFileTunnelClient? client;
    File? target;
    try {
      client = await session.createFileClient(deviceId: deviceId);
      if (client == null) {
        if (_disposed || !mounted) return;
        setState(() {
          _downloads[key] = const _AttachmentDownload(
            phase: _AttachmentPhase.failed,
            failure: RemoteFileTunnelFailure.network,
          );
        });
        return;
      }
      if (_disposed || !mounted) {
        await client.dispose();
        return;
      }
      _downloadClients.add(client);

      final previousPath =
          current?.phase == _AttachmentPhase.failed ? current?.filePath : null;
      if (previousPath != null) {
        final residue = File(previousPath);
        try {
          if (await residue.exists()) await residue.delete();
        } on Object {
          // Best effort: a new target name is picked below anyway.
        }
        target = residue;
      } else {
        target = await remoteDownloadTargetFile(
          deviceId: deviceId,
          fileName: attachment.filename,
        );
      }
      if (_disposed || !mounted) return;
      final file = target;
      setState(() {
        _downloads[key] = _AttachmentDownload(
          phase: _AttachmentPhase.running,
          filePath: file.path,
          total: expectedTotal,
        );
      });
      await client.download(
        virtualPath,
        file,
        onProgress: (received, total) {
          if (_disposed || !mounted) return;
          setState(() {
            _downloads[key] = _AttachmentDownload(
              phase: _AttachmentPhase.running,
              received: received,
              filePath: file.path,
              total: total != null && total > 0 ? total : expectedTotal,
            );
          });
        },
      );
      if (_disposed || !mounted) return;
      setState(() {
        _downloads[key] = _AttachmentDownload(
          phase: _AttachmentPhase.saved,
          filePath: file.path,
          total: expectedTotal,
        );
      });
    } on RemoteFileTunnelException catch (error) {
      if (_disposed || !mounted) return;
      setState(() {
        _downloads[key] = _AttachmentDownload(
          phase: _AttachmentPhase.failed,
          failure: error.kind,
          filePath: target?.path ?? current?.filePath,
        );
      });
    } on Object {
      if (_disposed || !mounted) return;
      setState(() {
        _downloads[key] = _AttachmentDownload(
          phase: _AttachmentPhase.failed,
          failure: RemoteFileTunnelFailure.network,
          filePath: target?.path ?? current?.filePath,
        );
      });
    } finally {
      if (client != null) {
        _downloadClients.remove(client);
        try {
          await client.dispose();
        } on Object {
          // Already closed.
        }
      }
    }
  }

  /// Opens a downloaded attachment with the system's default app.
  Future<void> _openAttachment(
    String messageId,
    RemoteChatAttachment attachment,
  ) async {
    final key = _downloadKey(messageId, attachment);
    final state = _downloads[key];
    final path = state?.filePath;
    if (state?.phase != _AttachmentPhase.saved || path == null) return;
    final l10n = AppLocalizations.of(context)!;
    try {
      final result = await OpenFilex.open(
        path,
        type: attachment.mimeType.isEmpty ? null : attachment.mimeType,
      );
      if (result.type == ResultType.done || !mounted) return;
      showAppSnackBar(
        context,
        message: result.message.isEmpty
            ? l10n.remoteChatOpenFailed
            : '${l10n.remoteChatOpenFailed}: ${result.message}',
        type: NotificationType.error,
      );
    } on Object catch (error) {
      if (!mounted) return;
      showAppSnackBar(
        context,
        message: '${l10n.remoteChatOpenFailed}: $error',
        type: NotificationType.error,
      );
    }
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
                    itemBuilder: (context, index) {
                      final message = messages[index];
                      return _Bubble(
                        message: message,
                        expanded: _processExpanded[message.id] ?? false,
                        onToggleProcess: () => _toggleProcess(message.id),
                        downloadOf: (attachment) =>
                            _downloads[_downloadKey(message.id, attachment)],
                        onDownload: (attachment) => unawaited(
                          _downloadAttachment(message.id, attachment),
                        ),
                        onOpen: (attachment) =>
                            unawaited(_openAttachment(message.id, attachment)),
                      );
                    },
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

enum _AttachmentPhase { idle, running, saved, failed }

/// UI state of one generated-file download.
class _AttachmentDownload {
  const _AttachmentDownload({
    this.phase = _AttachmentPhase.idle,
    this.received = 0,
    this.total,
    this.filePath,
    this.failure,
  });

  final _AttachmentPhase phase;
  final int received;
  final int? total;

  /// Local path: the partial file while running, the saved file once done.
  final String? filePath;
  final RemoteFileTunnelFailure? failure;
}

class _Bubble extends StatelessWidget {
  const _Bubble({
    required this.message,
    required this.expanded,
    required this.onToggleProcess,
    required this.downloadOf,
    required this.onDownload,
    required this.onOpen,
  });

  final RemoteChatMessage message;
  final bool expanded;
  final VoidCallback onToggleProcess;
  final _AttachmentDownload? Function(RemoteChatAttachment) downloadOf;
  final void Function(RemoteChatAttachment) onDownload;
  final void Function(RemoteChatAttachment) onOpen;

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
        child: fromUser || message.isError
            ? Text(
                // A streaming answer gets a caret so "one character at a time"
                // is visible even when a token arrives as a whole word.
                message.streaming ? '${message.text}▍' : message.text,
                style: TextStyle(fontSize: 15, height: 1.4, color: foreground),
              )
            : _AssistantBubbleBody(
                message: message,
                foreground: foreground,
                expanded: expanded,
                onToggleProcess: onToggleProcess,
                downloadOf: downloadOf,
                onDownload: onDownload,
                onOpen: onOpen,
              ),
      ),
    );
  }
}

/// The layered content of an assistant bubble: foldable process on top,
/// Markdown answer in the middle, generated-file cards, then the terminal
/// state (cancelled / failed / empty).
class _AssistantBubbleBody extends StatelessWidget {
  const _AssistantBubbleBody({
    required this.message,
    required this.foreground,
    required this.expanded,
    required this.onToggleProcess,
    required this.downloadOf,
    required this.onDownload,
    required this.onOpen,
  });

  final RemoteChatMessage message;
  final Color foreground;
  final bool expanded;
  final VoidCallback onToggleProcess;
  final _AttachmentDownload? Function(RemoteChatAttachment) downloadOf;
  final void Function(RemoteChatAttachment) onDownload;
  final void Function(RemoteChatAttachment) onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final streaming = message.streaming;
    final hasProcess = message.hasProcess;
    final showProcess = hasProcess || streaming;
    final hasText = message.text.isNotEmpty;
    final hasAttachments = message.attachments.isNotEmpty;
    final cancelled = message.status == RemoteTurnStatus.cancelled;
    final failed = message.status == RemoteTurnStatus.failed;
    // Only a completed-but-empty turn gets the placeholder: a cancelled or
    // failed one already says why it is empty.
    final showPlaceholder =
        !streaming &&
        !cancelled &&
        !failed &&
        !hasText &&
        !hasAttachments &&
        !hasProcess;

    final children = <Widget>[];
    if (showProcess) {
      children.add(
        _ProcessSection(
          message: message,
          expanded: expanded,
          onToggle: hasProcess ? onToggleProcess : null,
        ),
      );
    }
    if (hasText) {
      children.add(
        Padding(
          padding: EdgeInsets.only(top: showProcess ? 6 : 0),
          child: MarkdownWithCodeHighlight(
            // The block renderer has no caret of its own; the same trailing
            // caret as the plain bubble keeps "still arriving" visible.
            text: streaming ? '${message.text}▍' : message.text,
            streaming: streaming,
            baseStyle: TextStyle(fontSize: 15, height: 1.4, color: foreground),
            conversationId: message.id,
            detailsStateKey: message.id,
          ),
        ),
      );
    }
    if (hasAttachments) {
      for (final attachment in message.attachments) {
        children.add(
          Padding(
            padding: EdgeInsets.only(
              top: (hasText || showProcess || children.isNotEmpty) ? 8 : 0,
            ),
            child: _AttachmentCard(
              attachment: attachment,
              download: downloadOf(attachment),
              onDownload: () => onDownload(attachment),
              onOpen: () => onOpen(attachment),
            ),
          ),
        );
      }
    }
    if (cancelled) {
      children.add(
        Padding(
          padding: EdgeInsets.only(top: children.isEmpty ? 0 : 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Lucide.Ban, size: 13, color: cs.onSurfaceVariant),
              const SizedBox(width: 4),
              Text(
                l10n.remoteChatCancelled,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: AppFontWeights.medium,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (failed) {
      final reason = message.errorText.isNotEmpty
          ? message.errorText
          : l10n.remoteChatFailed;
      children.add(
        Padding(
          padding: EdgeInsets.only(top: children.isEmpty ? 0 : 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1.5),
                child: Icon(Lucide.CircleAlert, size: 13, color: cs.error),
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  reason,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.35,
                    color: cs.error,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (showPlaceholder) {
      children.add(
        Text(
          l10n.remoteChatEmptyReply,
          style: TextStyle(
            fontSize: 13,
            height: 1.4,
            color: cs.onSurfaceVariant,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}

/// Streaming header while the turn runs; a one-line summary once it ended.
/// Tapping folds/unfolds the details (thinking, progress, tool calls).
class _ProcessSection extends StatelessWidget {
  const _ProcessSection({
    required this.message,
    required this.expanded,
    required this.onToggle,
  });

  final RemoteChatMessage message;
  final bool expanded;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final streaming = message.streaming;
    final headerText = streaming
        ? _phaseLabel(l10n, message.phase)
        : _summaryLabel(l10n, message);
    final canToggle = onToggle != null;

    final header = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (streaming)
            SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: cs.onSurfaceVariant,
              ),
            )
          else
            Icon(Lucide.Brain, size: 13, color: cs.onSurfaceVariant),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              headerText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: AppFontWeights.medium,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          if (canToggle) ...[
            const SizedBox(width: 2),
            Icon(
              expanded ? Lucide.ChevronDown : Lucide.ChevronRight,
              size: 14,
              color: cs.onSurfaceVariant,
            ),
          ],
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(8),
            child: header,
          ),
        ),
        if (expanded && canToggle)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _ProcessDetails(message: message),
          ),
      ],
    );
  }

  static String _phaseLabel(AppLocalizations l10n, RemoteTurnPhase phase) {
    return switch (phase) {
      RemoteTurnPhase.thinking => l10n.remoteChatPhaseThinking,
      RemoteTurnPhase.retrieving => l10n.remoteChatPhaseRetrieving,
      RemoteTurnPhase.tool => l10n.remoteChatPhaseTool,
      RemoteTurnPhase.writing => l10n.remoteChatPhaseWriting,
    };
  }

  static String _summaryLabel(AppLocalizations l10n, RemoteChatMessage message) {
    final parts = <String>[l10n.remoteChatProcess];
    if (message.progress.isNotEmpty) {
      parts.add(l10n.remoteChatProcessRetrieval(message.progress.length));
    }
    if (message.tools.isNotEmpty) {
      parts.add(l10n.remoteChatProcessTools(message.tools.length));
    }
    return parts.join(' · ');
  }
}

class _ProcessDetails extends StatelessWidget {
  const _ProcessDetails({required this.message});

  final RemoteChatMessage message;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final thinking = message.thinking.trim();
    final children = <Widget>[];

    if (thinking.isNotEmpty) {
      children.add(
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(maxHeight: 220),
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
          decoration: BoxDecoration(
            color: colors.surfaceFill,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: colors.hairline),
          ),
          child: SingleChildScrollView(
            child: Text(
              thinking,
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
        ),
      );
    }

    for (final line in message.progress) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Container(
                  width: 4,
                  height: 4,
                  decoration: BoxDecoration(
                    color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                    shape: BoxShape.circle,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  line,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    height: 1.35,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    for (final tool in message.tools) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  _toolIcon(tool.name),
                  size: 13,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: _toolLabel(l10n, tool.name),
                        style: TextStyle(
                          fontWeight: AppFontWeights.medium,
                          color: cs.onSurface,
                        ),
                      ),
                      if (tool.summary.isNotEmpty)
                        TextSpan(
                          text: '  ${tool.summary}',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                    ],
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, height: 1.35),
                ),
              ),
              const SizedBox(width: 6),
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: tool.done
                    ? Icon(Lucide.Check, size: 13, color: colors.success)
                    : SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}

/// One generated-file card with its download / open / retry affordance.
class _AttachmentCard extends StatelessWidget {
  const _AttachmentCard({
    required this.attachment,
    required this.download,
    required this.onDownload,
    required this.onOpen,
  });

  final RemoteChatAttachment attachment;
  final _AttachmentDownload? download;
  final VoidCallback onDownload;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final phase = download?.phase ?? _AttachmentPhase.idle;
    final running = phase == _AttachmentPhase.running;
    final saved = phase == _AttachmentPhase.saved;
    final failed = phase == _AttachmentPhase.failed;
    final downloadable = attachment.downloadable;
    final received = download?.received ?? 0;
    final total = download?.total;
    final progress = running && total != null && total > 0
        ? (received / total).clamp(0.0, 1.0)
        : null;

    void handleTap() {
      if (!downloadable || running) return;
      if (saved) {
        onOpen();
      } else {
        onDownload();
      }
    }

    final Widget subtitle;
    if (failed) {
      final reason = remoteFileFailureMessage(
        l10n,
        download?.failure ?? RemoteFileTunnelFailure.network,
      );
      subtitle = Text(
        '${l10n.remoteFilesDownloadFailed} · $reason',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 11, height: 1.3, color: cs.error),
      );
    } else if (running) {
      subtitle = Row(
        children: [
          Expanded(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(value: progress, minHeight: 3),
            ),
          ),
          if (progress != null) ...[
            const SizedBox(width: 6),
            Text(
              '${(progress * 100).round()}%',
              style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
            ),
          ],
        ],
      );
    } else if (!downloadable) {
      subtitle = Text(
        l10n.remoteChatAttachmentNoDownload,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
      );
    } else {
      final size = attachment.sizeBytes > 0
          ? formatRemoteBytes(attachment.sizeBytes)
          : '';
      final label = saved
          ? [
              if (size.isNotEmpty) size,
              l10n.remoteFilesDownloaded,
            ].join(' · ')
          : size;
      subtitle = Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          color: saved ? colors.success : cs.onSurfaceVariant,
        ),
      );
    }

    final Widget trailing;
    if (!downloadable) {
      trailing = Padding(
        padding: const EdgeInsets.all(8),
        child: Icon(Lucide.Ban, size: 15, color: cs.onSurfaceVariant),
      );
    } else if (running) {
      trailing = Padding(
        padding: const EdgeInsets.all(8),
        child: SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2, value: progress),
        ),
      );
    } else if (saved) {
      trailing = TextButton(
        onPressed: onOpen,
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
        ),
        child: Text(
          l10n.remoteChatOpen,
          style: TextStyle(
            fontSize: 12,
            fontWeight: AppFontWeights.semibold,
            color: cs.primary,
          ),
        ),
      );
    } else {
      trailing = IosIconButton(
        icon: failed ? Lucide.RotateCw : Lucide.Download,
        color: failed ? cs.error : cs.onSurfaceVariant,
        size: 17,
        tooltip: failed ? l10n.remoteRetry : l10n.remoteFilesDownload,
        onTap: onDownload,
      );
    }

    return Material(
      color: colors.surfaceFill,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: colors.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: downloadable && !running ? handleTap : null,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(9, 8, 6, 8),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  _attachmentIcon(attachment),
                  size: 17,
                  color: cs.primary,
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      attachment.filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: AppFontWeights.medium,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 3),
                    subtitle,
                  ],
                ),
              ),
              const SizedBox(width: 4),
              trailing,
            ],
          ),
        ),
      ),
    );
  }
}

String _toolLabel(AppLocalizations l10n, String name) {
  switch (name.toLowerCase()) {
    case 'web_search':
    case 'web_search_tool':
    case 'search_web':
      return l10n.remoteChatToolSearchWeb;
    case 'web_fetch':
    case 'web_fetch_tool':
    case 'fetch':
      return l10n.remoteChatToolFetchWeb;
    case 'exec':
    case 'execute':
    case 'run_code':
    case 'python':
    case 'bash':
    case 'shell':
      return l10n.remoteChatToolExec;
    case 'workspace_present':
      return l10n.remoteChatToolSaveFile;
    case 'read_skill':
      return l10n.remoteChatToolReadSkill;
    case 'workspace_list':
      return l10n.remoteChatToolListFiles;
    case 'workspace_read':
      return l10n.remoteChatToolReadFile;
    default:
      return name;
  }
}

IconData _toolIcon(String name) {
  switch (name.toLowerCase()) {
    case 'web_search':
    case 'web_search_tool':
    case 'search_web':
      return Lucide.Search;
    case 'web_fetch':
    case 'web_fetch_tool':
    case 'fetch':
      return Lucide.Globe;
    case 'exec':
    case 'execute':
    case 'run_code':
    case 'python':
    case 'bash':
    case 'shell':
      return Lucide.Terminal;
    case 'workspace_present':
      return Lucide.FileUp;
    case 'read_skill':
      return Lucide.BookOpen;
    case 'workspace_list':
      return Lucide.Folder;
    case 'workspace_read':
      return Lucide.FileText;
    default:
      return Lucide.Wrench;
  }
}

IconData _attachmentIcon(RemoteChatAttachment attachment) {
  final name = attachment.filename.toLowerCase();
  final ext = name.contains('.') ? name.substring(name.lastIndexOf('.') + 1) : '';
  final mime = attachment.mimeType.toLowerCase();
  if (mime.startsWith('image/') ||
      const <String>{'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp', 'svg', 'heic'}
          .contains(ext)) {
    return Lucide.FileImage;
  }
  if (const <String>{'xls', 'xlsx', 'csv', 'tsv', 'ods'}.contains(ext) ||
      mime.contains('spreadsheet') ||
      mime.contains('excel')) {
    return Lucide.FileSpreadsheet;
  }
  if (const <String>{'ppt', 'pptx', 'odp'}.contains(ext) ||
      mime.contains('presentation') ||
      mime.contains('powerpoint')) {
    return Lucide.FileType;
  }
  if (const <String>{'zip', 'rar', '7z', 'tar', 'gz'}.contains(ext) ||
      mime.contains('zip') ||
      mime.contains('compressed')) {
    return Lucide.FileArchive;
  }
  if (const <String>{'mp3', 'wav', 'm4a', 'flac', 'ogg', 'aac'}.contains(ext) ||
      mime.startsWith('audio/')) {
    return Lucide.FileAudio;
  }
  if (const <String>{'mp4', 'mov', 'mkv', 'avi', 'webm'}.contains(ext) ||
      mime.startsWith('video/')) {
    return Lucide.FileVideo;
  }
  if (const <String>{
    'dart', 'py', 'js', 'ts', 'json', 'yaml', 'yml', 'xml', 'html', 'css',
    'java', 'go', 'rs', 'c', 'cpp', 'sh', 'sql',
  }.contains(ext)) {
    return Lucide.FileCode;
  }
  return Lucide.FileText;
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
