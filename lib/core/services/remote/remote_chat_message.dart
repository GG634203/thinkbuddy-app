/// Structured transcript model for the phone-side remote chat.
///
/// The desktop streams one turn as up to thousands of `stream_event` frames of
/// very different kinds (`thinking`, `progress`, `tool_call`, `tool_result`,
/// `content`, …). Only `content` is the answer; everything else is process or
/// metadata. [RemoteChatMessage] keeps those layers apart so the chat page can
/// render the answer as Markdown, fold the process, and offer the files the
/// desktop generated.
///
/// This file is deliberately free of Flutter imports: it is exercised by plain
/// unit tests through `remote_session_service.dart` (which re-exports it).
library;

/// Prefix of the desktop file-tunnel virtual path that serves workspace files.
///
/// `GET {relay}/relay/http` with `X-Relay-Path: /__tb_workspace/<ws>/<rel>`
/// returns the generated file whatever the desktop's folder whitelist says.
const String remoteWorkspacePathPrefix = '/__tb_workspace';

/// Virtual `X-Relay-Path` (before percent-encoding) of a generated workspace
/// file, or null when [workspaceId] / [relativePath] is empty — such an entry
/// cannot be addressed through the tunnel.
///
/// The result still carries non-ASCII characters and spaces on purpose:
/// [RelayPathCodec.encode] is what makes it wire-safe, in one place.
String? remoteWorkspaceVirtualPath(String workspaceId, String relativePath) {
  final ws = workspaceId.trim();
  var rel = relativePath.trim().replaceAll('\\', '/');
  if (ws.isEmpty || rel.isEmpty) return null;
  while (rel.startsWith('/')) {
    rel = rel.substring(1);
  }
  if (rel.isEmpty) return null;
  return '$remoteWorkspacePathPrefix/$ws/$rel';
}

/// How a turn ended.
///
/// `cancelled` is the user pressing Stop (or the desktop aborting on the
/// user's behalf): it is a normal outcome, never rendered as an error.
enum RemoteTurnStatus { streaming, completed, cancelled, failed }

/// What the turn is doing right now, for the streaming header line.
enum RemoteTurnPhase { thinking, retrieving, tool, writing }

/// One tool the desktop ran while answering.
///
/// Only the name, a short human summary and a completion flag are kept: the
/// raw `tool_result` body can be thousands of characters and belongs in the
/// desktop's log, not in a chat bubble.
class RemoteToolCall {
  const RemoteToolCall({
    required this.id,
    required this.name,
    required this.summary,
    this.done = false,
    this.resultSummary = '',
  });

  /// `call_id` from the desktop (or a synthetic id when the frame had none).
  final String id;

  /// Raw tool name, e.g. `web_search`, `exec`, `workspace_present`.
  final String name;

  /// Short human-readable argument hint (query, url, first line of code, …).
  final String summary;

  /// True once the matching `tool_result` arrived. A turn that ends without
  /// it (cancelled mid-tool) simply keeps the row unfinished.
  final bool done;

  /// First line of the result, truncated; never rendered in full.
  final String resultSummary;

  RemoteToolCall copyWith({bool? done, String? resultSummary}) =>
      RemoteToolCall(
        id: id,
        name: name,
        summary: summary,
        done: done ?? this.done,
        resultSummary: resultSummary ?? this.resultSummary,
      );
}

/// A file the desktop generated during the turn.
class RemoteChatAttachment {
  const RemoteChatAttachment({
    required this.filename,
    this.workspaceId = '',
    this.relativePath = '',
    this.sizeBytes = 0,
    this.mimeType = '',
    this.title = '',
    this.caption = '',
    this.url = '',
  });

  final String filename;

  /// `ws_…` from `workspace_items[]`; empty for legacy `artifacts[]` entries.
  final String workspaceId;

  /// Path relative to the desktop workspace, e.g. `outputs/chat/…/x.docx`.
  final String relativePath;

  final int sizeBytes;
  final String mimeType;

  /// Optional presentational extras from `workspace_items[]`.
  final String title;
  final String caption;

  /// Desktop item URL (`/files/workspace-items/…`); used for dedupe only.
  final String url;

  /// A file is downloadable only when the virtual workspace path can be built:
  /// a `workspace_id` plus a `relative_path` that still has a segment left
  /// after leading slashes are stripped (e.g. `'////'` yields no path).
  bool get downloadable => virtualPath != null;

  /// Unencoded `X-Relay-Path`; null when [downloadable] is false.
  String? get virtualPath =>
      remoteWorkspaceVirtualPath(workspaceId, relativePath);

  /// Stable identity across rebuilds, for download-state bookkeeping.
  String get key {
    if (workspaceId.isNotEmpty && relativePath.isNotEmpty) {
      return 'ws:$workspaceId|$relativePath';
    }
    if (relativePath.isNotEmpty) return 'rel:$relativePath';
    if (url.isNotEmpty) return 'url:$url';
    return 'file:$filename|$sizeBytes';
  }

  /// Whether [other] names the same file on disk, even if one side came from
  /// a legacy `artifacts[]` entry (no `workspace_id`) and the other from
  /// `workspace_items[]`.
  bool matches(RemoteChatAttachment other) {
    if (workspaceId.isNotEmpty &&
        workspaceId == other.workspaceId &&
        relativePath.isNotEmpty &&
        relativePath == other.relativePath) {
      return true;
    }
    if (relativePath.isNotEmpty && relativePath == other.relativePath) {
      return true;
    }
    if (url.isNotEmpty && url == other.url) return true;
    // Filename + size is only a fallback for entries that lack a path (a
    // legacy artifact without `relative_path`): two files with different
    // relative paths are different files even when name and size collide.
    if (filename.isNotEmpty &&
        filename == other.filename &&
        sizeBytes == other.sizeBytes &&
        (relativePath.isEmpty || other.relativePath.isEmpty) &&
        (sizeBytes > 0 ||
            (relativePath.isEmpty && other.relativePath.isEmpty))) {
      return true;
    }
    return false;
  }
}

/// One bubble on the chat page.
///
/// For a user message only [text] is set. For an assistant turn [text] is the
/// answer (`content` events only); [thinking], [progress], [tools] and
/// [attachments] are the surrounding process and generated files. Error
/// bubbles from `protocol_error` carry [isError].
class RemoteChatMessage {
  const RemoteChatMessage({
    required this.id,
    required this.fromUser,
    required this.text,
    this.streaming = false,
    this.isError = false,
    this.isSystem = false,
    this.thinking = '',
    this.progress = const <String>[],
    this.tools = const <RemoteToolCall>[],
    this.attachments = const <RemoteChatAttachment>[],
    this.status = RemoteTurnStatus.streaming,
    this.errorText = '',
    this.phase = RemoteTurnPhase.thinking,
  });

  final String id;
  final bool fromUser;
  final String text;

  /// True while the answer is still arriving.
  final bool streaming;

  /// Rendered distinctly; protocol errors and `relay.error` land here.
  final bool isError;

  /// Centered grey line ("已切换到电脑 …") loaded from a `role='system'` row.
  final bool isSystem;

  /// Model reasoning tokens (`thinking` events) — folded, never the answer.
  final String thinking;

  /// Deduplicated `progress` lines (RAG / stage log) — folded.
  final List<String> progress;

  /// Tool calls in order of appearance — folded.
  final List<RemoteToolCall> tools;

  /// Files generated during the turn, in order of appearance, deduplicated.
  final List<RemoteChatAttachment> attachments;

  /// Terminal state of an assistant turn; [RemoteTurnStatus.streaming] while
  /// it is still running.
  final RemoteTurnStatus status;

  /// User-facing failure reason when [status] is [RemoteTurnStatus.failed].
  final String errorText;

  /// Latest activity, drives the streaming header label.
  final RemoteTurnPhase phase;

  /// Whether there is anything to put in the foldable process section.
  bool get hasProcess =>
      thinking.trim().isNotEmpty || progress.isNotEmpty || tools.isNotEmpty;

  RemoteChatMessage copyWith({
    String? text,
    bool? streaming,
    String? thinking,
    List<String>? progress,
    List<RemoteToolCall>? tools,
    List<RemoteChatAttachment>? attachments,
    RemoteTurnStatus? status,
    String? errorText,
    RemoteTurnPhase? phase,
  }) => RemoteChatMessage(
    id: id,
    fromUser: fromUser,
    text: text ?? this.text,
    streaming: streaming ?? this.streaming,
    isError: isError,
    isSystem: isSystem,
    thinking: thinking ?? this.thinking,
    progress: progress ?? this.progress,
    tools: tools ?? this.tools,
    attachments: attachments ?? this.attachments,
    status: status ?? this.status,
    errorText: errorText ?? this.errorText,
    phase: phase ?? this.phase,
  );
}

// --- parsing helpers (pure, unit-testable) ---------------------------------

Map<String, Object?>? _asMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) {
    return value.map((key, v) => MapEntry(key.toString(), v));
  }
  return null;
}

String _string(Object? value) => value is String ? value.trim() : '';

int _intValue(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

/// First line of [raw], whitespace-collapsed, capped at [maxLength] chars.
String shortenRemoteText(String raw, {int maxLength = 80}) {
  final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.length <= maxLength) return collapsed;
  if (maxLength <= 1) return collapsed.substring(0, maxLength);
  return '${collapsed.substring(0, maxLength - 1)}…';
}

/// Human-readable argument hint for a `tool_call` frame.
///
/// Reads the first useful key out of `metadata.args` in priority order and
/// keeps only its first line, so an `exec` call shows `write_report(...)`
/// instead of a 40-line script.
String remoteToolSummary(Map<String, Object?> metadata) {
  final args = _asMap(metadata['args']);
  const keys = <String>[
    'query',
    'url',
    'uri',
    'command',
    'cmd',
    'code',
    'script',
    'file_path',
    'path',
    'relative_path',
    'filename',
    'skill',
    'skill_name',
    'name',
    'title',
    'prompt',
    'description',
    'input',
  ];
  if (args != null) {
    for (final key in keys) {
      final summary = _valueSummary(args[key]);
      if (summary.isNotEmpty) return summary;
    }
    for (final value in args.values) {
      final summary = _valueSummary(value);
      if (summary.isNotEmpty) return summary;
    }
  }
  for (final key in const <String>['query', 'url', 'path']) {
    final summary = _valueSummary(metadata[key]);
    if (summary.isNotEmpty) return summary;
  }
  return '';
}

String _valueSummary(Object? value) {
  if (value is String) {
    final line = value.split('\n').first;
    if (line.trim().isEmpty) return '';
    return shortenRemoteText(line);
  }
  if (value is List) {
    for (final item in value) {
      if (item is String && item.trim().isNotEmpty) {
        return shortenRemoteText(item.split('\n').first);
      }
    }
    return '';
  }
  if (value is num || value is bool) return value.toString();
  return '';
}

/// Extracts generated files from one `tool_result` frame's metadata.
///
/// `metadata.tool_metadata.workspace_items[]` wins over the legacy
/// `artifacts[]`; both lists are kept in order and deduplicated later by the
/// session (the same file can be reported by `exec` and again by
/// `workspace_present`).
List<RemoteChatAttachment> remoteAttachmentsFromToolResult(
  Map<String, Object?> metadata,
) {
  final toolMetadata = _asMap(metadata['tool_metadata']);
  if (toolMetadata == null) return const <RemoteChatAttachment>[];
  final fallbackWorkspaceId = _string(toolMetadata['workspace_id']);
  final out = <RemoteChatAttachment>[];
  void collect(Object? rawList, {required bool workspaceItems}) {
    if (rawList is! List) return;
    for (final raw in rawList) {
      final map = _asMap(raw);
      if (map == null) continue;
      final attachment = _parseAttachment(
        map,
        fallbackWorkspaceId: fallbackWorkspaceId,
        legacyArtifact: !workspaceItems,
      );
      if (attachment != null) out.add(attachment);
    }
  }

  collect(toolMetadata['workspace_items'], workspaceItems: true);
  collect(toolMetadata['artifacts'], workspaceItems: false);
  return out;
}

RemoteChatAttachment? _parseAttachment(
  Map<String, Object?> map, {
  required String fallbackWorkspaceId,
  required bool legacyArtifact,
}) {
  var relativePath = _string(map['relative_path']);
  if (relativePath.isEmpty && legacyArtifact) {
    final path = _string(map['path']);
    // Only a workspace-relative path can be addressed; absolute desktop paths
    // (drive letter or leading slash) are not usable through the virtual
    // prefix.
    if (path.isNotEmpty &&
        !path.startsWith('/') &&
        !path.startsWith('\\') &&
        !RegExp(r'^[A-Za-z]:').hasMatch(path)) {
      relativePath = path;
    }
  }
  var workspaceId = _string(map['workspace_id']);
  if (workspaceId.isEmpty) workspaceId = fallbackWorkspaceId;
  var filename = _string(map['filename']);
  if (filename.isEmpty && relativePath.isNotEmpty) {
    final normalized = relativePath.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    filename = slash >= 0 ? normalized.substring(slash + 1) : normalized;
  }
  if (filename.isEmpty) return null;
  return RemoteChatAttachment(
    filename: filename,
    workspaceId: workspaceId,
    relativePath: relativePath,
    sizeBytes: _intValue(map['size_bytes']),
    mimeType: _string(map['mime_type']),
    title: _string(map['title']),
    caption: _string(map['caption']),
    url: _string(map['url']),
  );
}

/// Appends [incoming] to [existing] without duplicates, preserving order.
///
/// When the same file shows up twice — first as a legacy artifact without a
/// `workspace_id`, later as a `workspace_items[]` entry — the addressable copy
/// replaces the placeholder so the download button lights up.
List<RemoteChatAttachment> mergeRemoteAttachments(
  List<RemoteChatAttachment> existing,
  Iterable<RemoteChatAttachment> incoming,
) {
  final result = List<RemoteChatAttachment>.of(existing);
  for (final item in incoming) {
    final index = result.indexWhere((entry) => entry.matches(item));
    if (index < 0) {
      result.add(item);
      continue;
    }
    final current = result[index];
    if (!current.downloadable && item.downloadable) {
      result[index] = item;
    } else if (current.title.isEmpty && item.title.isNotEmpty) {
      result[index] = current.copyWithDetails(
        title: item.title,
        caption: item.caption,
      );
    }
  }
  return result;
}

extension _AttachmentDetails on RemoteChatAttachment {
  RemoteChatAttachment copyWithDetails({String? title, String? caption}) =>
      RemoteChatAttachment(
        filename: filename,
        workspaceId: workspaceId,
        relativePath: relativePath,
        sizeBytes: sizeBytes,
        mimeType: mimeType,
        title: title ?? this.title,
        caption: caption ?? this.caption,
        url: url,
      );
}

// --- local persistence helpers (v2 §4.2) -----------------------------------

/// Part kind of the folded process layer stored beside the answer text.
///
/// Read back by this feature only; the local chat renderer never parses it
/// (an `UnknownPart` round-trips verbatim).
const String remoteProcessPartKind = 'remote_process';

/// Serialises the non-answer layers of [message] for
/// `message_parts(kind='remote_process')`. Version 1 (`"v":1`).
Map<String, Object?> remoteProcessToJson(
  RemoteChatMessage message, {
  String turnId = '',
  String deviceId = '',
}) => <String, Object?>{
  'v': 1,
  'turnId': turnId,
  'deviceId': deviceId,
  'status': message.status.name,
  'thinking': message.thinking,
  'progress': List<String>.of(message.progress),
  'tools': <Map<String, Object?>>[
    for (final tool in message.tools)
      <String, Object?>{
        'id': tool.id,
        'name': tool.name,
        'summary': tool.summary,
        'done': tool.done,
        'resultSummary': tool.resultSummary,
      },
  ],
  'attachments': <Map<String, Object?>>[
    for (final attachment in message.attachments)
      <String, Object?>{
        'filename': attachment.filename,
        'workspaceId': attachment.workspaceId,
        'relativePath': attachment.relativePath,
        'sizeBytes': attachment.sizeBytes,
        'mimeType': attachment.mimeType,
        'title': attachment.title,
        'caption': attachment.caption,
        'url': attachment.url,
      },
  ],
  'error': message.errorText,
  'phase': message.phase.name,
};

/// Rebuilds an assistant bubble from its stored answer [text] and process
/// [raw] JSON. Unknown shapes degrade to a plain completed answer instead of
/// throwing, so one corrupt row never blocks opening the conversation.
RemoteChatMessage remoteMessageFromProcessJson({
  required String id,
  required String text,
  Object? raw,
  RemoteTurnStatus status = RemoteTurnStatus.completed,
}) {
  var resolvedStatus = status;
  var thinking = '';
  var errorText = '';
  var phase = RemoteTurnPhase.writing;
  var progress = const <String>[];
  var tools = const <RemoteToolCall>[];
  var attachments = const <RemoteChatAttachment>[];
  final map = _asMap(raw);
  if (map != null) {
    resolvedStatus = switch (_string(map['status'])) {
      'streaming' => RemoteTurnStatus.streaming,
      'cancelled' => RemoteTurnStatus.cancelled,
      'failed' => RemoteTurnStatus.failed,
      'completed' => RemoteTurnStatus.completed,
      _ => resolvedStatus,
    };
    thinking = map['thinking'] is String ? map['thinking'] as String : '';
    errorText = map['error'] is String ? map['error'] as String : '';
    phase = switch (_string(map['phase'])) {
      'thinking' => RemoteTurnPhase.thinking,
      'retrieving' => RemoteTurnPhase.retrieving,
      'tool' => RemoteTurnPhase.tool,
      'writing' => RemoteTurnPhase.writing,
      _ => phase,
    };
    final rawProgress = map['progress'];
    if (rawProgress is List) {
      progress = <String>[
        for (final item in rawProgress)
          if (item is String) item,
      ];
    }
    final rawTools = map['tools'];
    if (rawTools is List) {
      tools = <RemoteToolCall>[
        for (final item in rawTools)
          if (_asMap(item) case final tool?)
            RemoteToolCall(
              id: tool['id'] is String ? tool['id'] as String : '',
              name: tool['name'] is String ? tool['name'] as String : '',
              summary: tool['summary'] is String ? tool['summary'] as String : '',
              done: tool['done'] == true,
              resultSummary: tool['resultSummary'] is String
                  ? tool['resultSummary'] as String
                  : '',
            ),
      ];
    }
    final rawAttachments = map['attachments'];
    if (rawAttachments is List) {
      attachments = <RemoteChatAttachment>[
        for (final item in rawAttachments)
          if (_asMap(item) case final file?)
            RemoteChatAttachment(
              filename: file['filename'] is String
                  ? file['filename'] as String
                  : '',
              workspaceId: file['workspaceId'] is String
                  ? file['workspaceId'] as String
                  : '',
              relativePath: file['relativePath'] is String
                  ? file['relativePath'] as String
                  : '',
              sizeBytes: _intValue(file['sizeBytes']),
              mimeType: file['mimeType'] is String
                  ? file['mimeType'] as String
                  : '',
              title: file['title'] is String ? file['title'] as String : '',
              caption: file['caption'] is String ? file['caption'] as String : '',
              url: file['url'] is String ? file['url'] as String : '',
            ),
      ];
    }
  }
  return RemoteChatMessage(
    id: id,
    fromUser: false,
    text: text,
    streaming: false,
    thinking: thinking,
    progress: List<String>.unmodifiable(progress),
    tools: List<RemoteToolCall>.unmodifiable(tools),
    attachments: List<RemoteChatAttachment>.unmodifiable(attachments),
    status: resolvedStatus,
    errorText: errorText,
    phase: phase,
  );
}
