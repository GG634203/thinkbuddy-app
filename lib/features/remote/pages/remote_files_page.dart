import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/remote/file_tunnel_client.dart';
import '../../../core/services/remote/relay_token_client.dart';
import '../../../core/services/remote/remote_session_service.dart';
import '../../../icons/lucide_adapter.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_tactile.dart';
import '../../../utils/app_directories.dart';
import 'package:Kelivo/theme/app_font_weights.dart';
import 'package:Kelivo/theme/app_semantic_colors.dart';

import '../controllers/remote_controller.dart';
import 'remote_pairing_page.dart';

/// Bytes of a text file kept in memory for preview (the contract's 64 KiB).
const int remotePreviewBytes = 64 * 1024;

/// Opens [path] for preview.
///
/// A 64 KiB `Range` probe is enough for text preview and tells us the real
/// size without downloading an image twice. Images (and any response whose
/// total length is unknown) need the full response instead: cancelling the
/// probe and opening the path again avoids handing `Image.file` a truncated
/// image. An empty file may answer `416` to any `Range`, in which case the
/// path is opened without a Range rather than surfacing a range error.
Future<RemoteFileHandle> openRemotePreviewHandle(
  RemoteFileTunnelClient client,
  String path, {
  int prefixBytes = remotePreviewBytes,
}) async {
  RemoteFileHandle? probe;
  try {
    probe = await client.open(path, from: 0, to: prefixBytes - 1);
  } on RemoteFileTunnelException catch (error) {
    if (error.kind != RemoteFileTunnelFailure.rangeNotSatisfiable) rethrow;
  }
  if (probe == null) return client.open(path);
  if (probe.totalBytes == 0) return probe;
  if (probe.totalBytes > 0 && !probe.isImage) return probe;
  await probe.cancel();
  return client.open(path);
}

/// Remote file browser over the HTTP file tunnel (`GET /relay/http`).
///
/// The phone never sees `relay.http.*` frames — the relay turns them into
/// ordinary HTTP. This page lists directories, previews text/images, and
/// streams downloads to `remote_downloads/<deviceId>/<fileName>`.
class RemoteFilesPage extends StatefulWidget {
  const RemoteFilesPage({super.key, required this.desktop});

  final PairedDesktop desktop;

  @override
  State<RemoteFilesPage> createState() => _RemoteFilesPageState();
}

class _RemoteFilesPageState extends State<RemoteFilesPage> {
  final TextEditingController _pathCtl = TextEditingController();
  final List<Directory> _tempDirs = <Directory>[];
  RemoteSessionService? _session;
  RemoteFileTunnelClient? _client;

  /// The path reported by the desktop for the current listing (real path).
  String _resolvedPath = '';
  List<RemoteDirEntry> _entries = const <RemoteDirEntry>[];
  bool _truncated = false;
  bool _loading = true;
  bool _includeHidden = false;
  bool _previewLoading = false;
  bool _downloading = false;
  int _received = 0;
  int? _total;
  RemoteFileTunnelFailure? _failure;
  String? _savedName;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    _session = context.read<RemoteController>().session;
    _pathCtl.text = '/';
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _disposed = true;
    final session = _session;
    if (session != null) unawaited(session.leaveFileBrowsing());
    for (final dir in _tempDirs) {
      unawaited(dir.delete(recursive: true).catchError((Object _) => dir));
    }
    _pathCtl.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    final session = _session!;
    RemoteFileTunnelClient? client;
    try {
      client = await session.enterFileBrowsing(
        deviceId: widget.desktop.deviceId,
      );
    } on RelayHttpException catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _failure = RemoteFileTunnelFailure.unauthorized;
        });
      }
      return;
    } on Object {
      if (mounted) {
        setState(() {
          _loading = false;
          _failure = RemoteFileTunnelFailure.network;
        });
      }
      return;
    }
    if (!mounted || _disposed) return;
    if (client == null) {
      setState(() {
        _loading = false;
        _failure = RemoteFileTunnelFailure.network;
      });
      return;
    }
    _client = client;
    await _load(_pathCtl.text.trim());
  }

  Future<void> _load(String path) async {
    final client = _client;
    if (client == null || _disposed || path.trim().isEmpty) return;
    setState(() {
      _loading = true;
      _failure = null;
      _savedName = null;
    });
    try {
      final listing = await client.list(path.trim(), includeHidden: _includeHidden);
      if (!mounted || _disposed) return;
      setState(() {
        _loading = false;
        _resolvedPath = listing.path;
        _entries = listing.entries;
        _truncated = listing.truncated;
        _pathCtl.text = listing.path;
      });
    } on RemoteFileTunnelException catch (error) {
      if (!mounted || _disposed) return;
      setState(() {
        _loading = false;
        _failure = error.kind;
        _entries = const <RemoteDirEntry>[];
        _truncated = false;
      });
    }
  }

  Future<void> _toggleHidden() async {
    setState(() => _includeHidden = !_includeHidden);
    await _load(_resolvedPath.isEmpty ? _pathCtl.text.trim() : _resolvedPath);
  }

  Future<void> _goUp() async {
    final parent = _parentOf(_resolvedPath);
    if (parent == null) return;
    _pathCtl.text = parent;
    await _load(parent);
  }

  Future<void> _openEntry(RemoteDirEntry entry) async {
    final client = _client;
    if (client == null || _disposed) return;
    final path = _join(_resolvedPath, entry.name);
    if (entry.isDir) {
      _pathCtl.text = path;
      await _load(path);
      return;
    }
    await _openFile(client, path, entry.name);
  }

  Future<void> _openFile(
    RemoteFileTunnelClient client,
    String remotePath,
    String fileName,
  ) async {
    if (_previewLoading || _downloading) return;
    setState(() {
      _previewLoading = true;
      _failure = null;
      _savedName = null;
    });
    RemoteFileHandle? handle;
    try {
      handle = await openRemotePreviewHandle(client, remotePath);
      if (_disposed || !mounted) {
        await handle.cancel();
        return;
      }
      if (handle.totalBytes == 0) {
        // Empty file: never issue a body/range request for it, and never
        // surface a 416 as a malformed-file error.
        final empty = handle;
        handle = null;
        await empty.cancel();
        if (!mounted || _disposed) return;
        setState(() => _previewLoading = false);
        if (empty.isText) {
          await _showPreview(
            fileName,
            _PreviewData.text('', truncated: false),
          );
        }
        return;
      }
      if (handle.isText) {
        final bytes = await handle.readPrefix(remotePreviewBytes);
        final text = utf8.decode(bytes, allowMalformed: true);
        final truncated =
            handle.totalBytes > remotePreviewBytes ||
            (handle.totalBytes < 0 && bytes.length >= remotePreviewBytes);
        if (!mounted || _disposed) return;
        setState(() => _previewLoading = false);
        await _showPreview(
          fileName,
          _PreviewData.text(text, truncated: truncated),
        );
      } else if (handle.isImage) {
        final data = await _downloadToTemp(handle, fileName);
        if (data == null || !mounted || _disposed) return;
        setState(() => _previewLoading = false);
        await _showPreview(fileName, _PreviewData.image(data));
      } else {
        await handle.cancel();
        handle = null;
        if (mounted) setState(() => _previewLoading = false);
        await _downloadEntry(remotePath, fileName);
      }
    } on RemoteFileTunnelException catch (error) {
      if (!mounted || _disposed) return;
      setState(() {
        _previewLoading = false;
        _failure = error.kind;
      });
    } on Object {
      if (!mounted || _disposed) return;
      setState(() {
        _previewLoading = false;
        _failure = RemoteFileTunnelFailure.network;
      });
    } finally {
      if (handle != null) {
        try {
          await handle.cancel();
        } on Object {
          // Already finished/cancelled.
        }
      }
    }
  }

  Future<void> _repairPairing() async {
    final controller = context.read<RemoteController>();
    final desktop = await Navigator.of(context).push<PairedDesktop>(
      MaterialPageRoute(builder: (_) => const RemotePairingPage()),
    );
    if (!mounted || desktop == null) return;
    unawaited(controller.open(desktop));
    Navigator.of(context).maybePop();
  }

  Future<File?> _downloadToTemp(RemoteFileHandle handle, String fileName) async {
    final dir = await Directory.systemTemp.createTemp('tb_remote_preview_');
    if (_disposed) {
      unawaited(dir.delete(recursive: true).catchError((Object _) => dir));
      return null;
    }
    _tempDirs.add(dir);
    final safe = _safeFileName(fileName);
    final file = File('${dir.path}${Platform.pathSeparator}$safe');
    final sink = file.openWrite();
    try {
      await for (final chunk in handle.bytes) {
        if (_disposed) break;
        sink.add(chunk);
      }
    } finally {
      try {
        await sink.flush();
        await sink.close();
      } on Object {
        // The original stream error (if any) is the interesting one.
      }
    }
    if (_disposed) return null;
    return file;
  }

  Future<void> _showPreview(String title, _PreviewData data) async {
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _RemotePreviewPage(title: title, data: data),
      ),
    );
  }

  Future<void> _downloadEntry(String remotePath, String fileName) async {
    final client = _client;
    if (client == null || _downloading || _disposed) return;
    setState(() {
      _downloading = true;
      _received = 0;
      _total = null;
      _failure = null;
      _savedName = null;
    });
    try {
      final target = await _targetFile(fileName);
      await client.download(
        remotePath,
        target,
        onProgress: (received, total) {
          if (!mounted || _disposed) return;
          setState(() {
            _received = received;
            _total = total != null && total > 0 ? total : null;
          });
        },
      );
      if (!mounted || _disposed) return;
      setState(() {
        _downloading = false;
        _savedName = target.uri.pathSegments.isEmpty
            ? fileName
            : target.uri.pathSegments.last;
      });
    } on RemoteFileTunnelException catch (error) {
      if (!mounted || _disposed) return;
      setState(() {
        _downloading = false;
        _failure = error.kind;
      });
    } on Object {
      if (!mounted || _disposed) return;
      setState(() {
        _downloading = false;
        _failure = RemoteFileTunnelFailure.network;
      });
    }
  }

  Future<File> _targetFile(String fileName) async {
    final base = await AppDirectories.getAppDataDirectory();
    final device = _safeSegment(widget.desktop.deviceId);
    final dir = Directory(
      '${base.path}${Platform.pathSeparator}remote_downloads'
      '${Platform.pathSeparator}$device',
    );
    if (!await dir.exists()) await dir.create(recursive: true);
    final safe = _safeFileName(fileName);
    final sep = Platform.pathSeparator;
    var candidate = File('${dir.path}$sep$safe');
    if (!await candidate.exists()) return candidate;
    final dot = safe.lastIndexOf('.');
    final stem = dot > 0 ? safe.substring(0, dot) : safe;
    final ext = dot > 0 ? safe.substring(dot) : '';
    for (var i = 1; i < 1000; i++) {
      candidate = File('${dir.path}$sep$stem ($i)$ext');
      if (!await candidate.exists()) return candidate;
    }
    return File('${dir.path}$sep${DateTime.now().millisecondsSinceEpoch}_$safe');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final parent = _parentOf(_resolvedPath);
    final failure = _failure;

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
        title: Text(l10n.remoteFilesTitle),
        actions: [
          IosIconButton(
            icon: _includeHidden ? Lucide.EyeOff : Lucide.Eye,
            color: cs.onSurface,
            size: 22,
            tooltip: _includeHidden
                ? l10n.remoteFilesHideHidden
                : l10n.remoteFilesShowHidden,
            onTap: _toggleHidden,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            child: Row(
              children: [
                if (parent != null)
                  IosIconButton(
                    icon: Lucide.ArrowUp,
                    color: cs.onSurface,
                    size: 20,
                    tooltip: l10n.remoteFilesParent,
                    onTap: _goUp,
                  ),
                Expanded(
                  child: TextField(
                    controller: _pathCtl,
                    textInputAction: TextInputAction.go,
                    onSubmitted: (value) => _load(value),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: l10n.remoteFilesPathHint,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                    ),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                const SizedBox(width: 6),
                TextButton(
                  onPressed: () => _load(_pathCtl.text),
                  child: Text(l10n.remoteFilesGo),
                ),
              ],
            ),
          ),
          if (failure != null)
            _FilesBanner(
              text: _messageFor(l10n, failure),
              tone: _FilesBannerTone.error,
              actionLabel: failure == RemoteFileTunnelFailure.pairingRevoked
                  ? l10n.remoteRepairAction
                  : null,
              onAction: failure == RemoteFileTunnelFailure.pairingRevoked
                  ? () => unawaited(_repairPairing())
                  : null,
            ),
          if (_savedName != null)
            _FilesBanner(
              text: '${l10n.remoteFilesDownloaded}: $_savedName',
              tone: _FilesBannerTone.success,
            ),
          if (_downloading)
            _DownloadBar(
              label: l10n.remoteFilesDownloading,
              received: _received,
              total: _total,
            )
          else if (_previewLoading)
            const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _entries.isEmpty
                ? Center(
                    child: Text(
                      failure == null
                          ? l10n.remoteFilesEmpty
                          : l10n.remoteFilesErrorUnreachable,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: _entries.length + (_truncated ? 1 : 0),
                    separatorBuilder: (_, _) => Divider(
                      height: 1,
                      color: colors.hairline,
                    ),
                    itemBuilder: (context, index) {
                      if (index >= _entries.length) {
                        return Padding(
                          padding: const EdgeInsets.all(14),
                          child: Text(
                            l10n.remoteFilesTruncated,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        );
                      }
                      final entry = _entries[index];
                      final entryPath = _join(_resolvedPath, entry.name);
                      return _FileRow(
                        entry: entry,
                        onTap: () => _openEntry(entry),
                        onDownload: entry.isDir || _downloading
                            ? null
                            : () => _downloadEntry(entryPath, entry.name),
                        downloadTooltip: l10n.remoteFilesDownload,
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    required this.entry,
    required this.onTap,
    required this.onDownload,
    required this.downloadTooltip,
  });

  final RemoteDirEntry entry;
  final VoidCallback onTap;
  final VoidCallback? onDownload;
  final String downloadTooltip;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Row(
          children: [
            Icon(
              entry.isDir ? Lucide.Folder : Lucide.FileText,
              size: 20,
              color: entry.isDir ? cs.primary : cs.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: entry.isDir
                          ? AppFontWeights.semibold
                          : FontWeight.w400,
                    ),
                  ),
                  if (!entry.isDir)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        _formatBytes(entry.size),
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (onDownload != null)
              IosIconButton(
                icon: Lucide.Download,
                color: cs.onSurfaceVariant,
                size: 18,
                tooltip: downloadTooltip,
                onTap: onDownload!,
              )
            else if (entry.isDir)
              Icon(Lucide.ChevronRight, size: 18, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

class _DownloadBar extends StatelessWidget {
  const _DownloadBar({
    required this.label,
    required this.received,
    required this.total,
  });

  final String label;
  final int received;
  final int? total;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final total = this.total;
    final progress = total != null && total > 0
        ? (received / total).clamp(0.0, 1.0)
        : null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            total != null
                ? '$label ${_formatBytes(received)} / ${_formatBytes(total)}'
                : '$label ${_formatBytes(received)}',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          LinearProgressIndicator(value: progress, minHeight: 3),
        ],
      ),
    );
  }
}

enum _FilesBannerTone { error, success }

class _FilesBanner extends StatelessWidget {
  const _FilesBanner({
    required this.text,
    required this.tone,
    this.actionLabel,
    this.onAction,
  });

  final String text;
  final _FilesBannerTone tone;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = context.appColors;
    final background = tone == _FilesBannerTone.error
        ? cs.errorContainer
        : colors.successContainer;
    final foreground = tone == _FilesBannerTone.error
        ? cs.onErrorContainer
        : cs.onSurface;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.hairline),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 12, height: 1.35, color: foreground),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(
              onPressed: onAction,
              child: Text(
                actionLabel!,
                style: TextStyle(fontSize: 12, color: foreground),
              ),
            ),
        ],
      ),
    );
  }
}

class _PreviewData {
  const _PreviewData.text(this.text, {required this.truncated}) : file = null;
  const _PreviewData.image(this.file) : text = null, truncated = false;

  final String? text;
  final File? file;
  final bool truncated;
}

class _RemotePreviewPage extends StatelessWidget {
  const _RemotePreviewPage({required this.title, required this.data});

  final String title;
  final _PreviewData data;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final text = data.text;
    final file = data.file;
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
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: Column(
        children: [
          if (data.truncated)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              color: cs.secondaryContainer,
              child: Text(
                l10n.remoteFilesPreviewTruncated,
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSecondaryContainer,
                ),
              ),
            ),
          Expanded(
            child: text != null
                ? SingleChildScrollView(
                    padding: const EdgeInsets.all(14),
                    child: SelectableText(
                      text,
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                  )
                : file != null
                ? Center(
                    child: InteractiveViewer(
                      maxScale: 4,
                      child: Image.file(
                        file,
                        errorBuilder: (_, _, _) => Text(
                          l10n.remoteFilesErrorMalformed,
                          style: TextStyle(
                            fontSize: 13,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

String _messageFor(AppLocalizations l10n, RemoteFileTunnelFailure kind) {
  return switch (kind) {
    RemoteFileTunnelFailure.invalidPath => l10n.remoteFilesErrorInvalidPath,
    RemoteFileTunnelFailure.tooLarge => l10n.remoteFilesErrorTooLarge,
    RemoteFileTunnelFailure.rangeNotSatisfiable =>
      l10n.remoteFilesErrorMalformed,
    RemoteFileTunnelFailure.unreachable => l10n.remoteFilesErrorUnreachable,
    RemoteFileTunnelFailure.busy => l10n.remoteFilesErrorBusy,
    RemoteFileTunnelFailure.desktopTimeout => l10n.remoteFilesErrorTimeout,
    RemoteFileTunnelFailure.unauthorized => l10n.remoteFilesErrorUnauthorized,
    RemoteFileTunnelFailure.pairingRevoked =>
      l10n.remoteFilesErrorPairingRevoked,
    RemoteFileTunnelFailure.network => l10n.remoteFilesErrorNetwork,
    RemoteFileTunnelFailure.cancelled => l10n.remoteFilesErrorCancelled,
    RemoteFileTunnelFailure.malformed => l10n.remoteFilesErrorMalformed,
  };
}

/// Joins a listed directory and an entry name without assuming a separator:
/// the real path a desktop reports may use `/` or `\` depending on the OS.
String _join(String directory, String name) {
  if (directory.endsWith('/') || directory.endsWith('\\')) {
    return '$directory$name';
  }
  final sep = directory.contains('\\') && !directory.contains('/') ? '\\' : '/';
  return '$directory$sep$name';
}

String? _parentOf(String path) {
  var trimmed = path.trim();
  while (trimmed.length > 1 &&
      (trimmed.endsWith('/') || trimmed.endsWith('\\'))) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  if (trimmed.isEmpty || trimmed == '/') return null;
  final slash = trimmed.lastIndexOf('/');
  final backslash = trimmed.lastIndexOf('\\');
  final index = slash > backslash ? slash : backslash;
  if (index < 0) return '/';
  if (index == 0) return '/';
  final parent = trimmed.substring(0, index);
  // `C:` alone is not a directory: keep the root slash.
  if (parent.endsWith(':')) return '$parent/';
  return parent;
}

String _safeSegment(String value) {
  final cleaned = value.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  return cleaned.isEmpty ? 'device' : cleaned;
}

String _safeFileName(String name) {
  final cleaned = name
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return 'download';
  return cleaned;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = <String>['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = value >= 100 || value == value.roundToDouble() ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}
