import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../logging/flutter_logger.dart';
import 'relay_token_client.dart';
import 'remote_config.dart';
import 'remote_ticket_store.dart';

/// Content type the desktop uses for directory listings.
const String relayDirContentType = 'application/vnd.thinkbuddy.dir+json';

/// One entry of a directory listing (`GET /relay/http?...&__tb_list=1`).
///
/// The relay/desktop already returns entries ordered "directories first, then
/// names ascending"; the client renders that order as-is and never re-sorts.
class RemoteDirEntry {
  const RemoteDirEntry({
    required this.name,
    required this.isDir,
    required this.size,
    required this.modifiedAt,
  });

  final String name;
  final bool isDir;

  /// Bytes. `0` for directories.
  final int size;

  /// From `mtime` (epoch **seconds**). Null when the entry omitted it.
  final DateTime? modifiedAt;

  static RemoteDirEntry? tryParse(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    final name = raw['name'];
    final type = raw['type'];
    if (name is! String || name.isEmpty) return null;
    if (type != 'file' && type != 'dir') return null;
    final size = raw['size'];
    final mtime = raw['mtime'];
    final seconds = mtime is num ? mtime.toInt() : null;
    return RemoteDirEntry(
      name: name,
      isDir: type == 'dir',
      size: size is num ? size.toInt() : 0,
      modifiedAt: seconds == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              seconds * 1000,
              isUtc: true,
            ).toLocal(),
    );
  }
}

/// A parsed `__tb_list=1` response.
class RemoteDirListing {
  const RemoteDirListing({
    required this.path,
    required this.truncated,
    required this.entries,
  });

  /// The directory path the desktop answered for (verbatim; on the desktop it
  /// is the resolved real path, which is what breadcrumbs should follow).
  final String path;

  /// True when the directory had more than the server's page size (2000
  /// entries); the page shows a footer hint.
  final bool truncated;
  final List<RemoteDirEntry> entries;

  static RemoteDirListing parse(String body, {required String requestedPath}) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.malformed,
        message: 'directory listing is not JSON',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.malformed,
        message: 'directory listing is not an object',
      );
    }
    final rawEntries = decoded['entries'];
    final entries = <RemoteDirEntry>[];
    if (rawEntries is List) {
      for (final raw in rawEntries) {
        final entry = RemoteDirEntry.tryParse(raw);
        if (entry != null) entries.add(entry);
      }
    }
    final path = decoded['path'];
    return RemoteDirListing(
      path: path is String && path.isNotEmpty ? path : requestedPath,
      truncated: decoded['truncated'] == true,
      entries: entries,
    );
  }
}

/// Why a file-tunnel request failed, in terms the UI can act on.
///
/// Note what is *not* here: desktop-side codes such as `path_not_allowed`. The
/// relay only logs those; the phone receives a generic `502`, so the UI shows
/// one "cannot access this file" message instead of inventing a reason.
enum RemoteFileTunnelFailure {
  /// `400 invalid_relay_path` (or rejected locally before sending). Do not retry.
  invalidPath,

  /// `413 response_too_large` (response body above 1 GiB). Do not retry.
  tooLarge,

  /// `416` range not satisfiable.
  rangeNotSatisfiable,

  /// `502`: desktop refused, file missing, or outside the allowed directories.
  unreachable,

  /// `503`: the relay -> desktop queue / tunnel is full. Back off and retry.
  busy,

  /// `504`: the desktop did not return response headers within 60s.
  desktopTimeout,

  /// `401`/`403` on the tunnel endpoint.
  unauthorized,

  /// `403 {"code":"pairing_revoked"}`: this pair no longer exists on the
  /// desktop side, so no retry can succeed until the user pairs again.
  pairingRevoked,

  /// Transport failure (socket closed, DNS, timeout on our side).
  network,

  /// Caller left the page / disposed the client.
  cancelled,

  /// 2xx with an unusable body.
  malformed,
}

class RemoteFileTunnelException implements Exception {
  const RemoteFileTunnelException({
    required this.kind,
    this.statusCode,
    this.code = '',
    this.message = '',
  });

  final RemoteFileTunnelFailure kind;
  final int? statusCode;
  final String code;
  final String message;

  /// Whether retrying (with the same path) can plausibly succeed.
  bool get retryable =>
      kind == RemoteFileTunnelFailure.busy ||
      kind == RemoteFileTunnelFailure.desktopTimeout ||
      kind == RemoteFileTunnelFailure.network;

  @override
  String toString() =>
      'RemoteFileTunnelException(${kind.name}, status: $statusCode, code: $code)';
}

/// `X-Relay-Path` codec.
///
/// The relay rejects raw spaces, control characters and backslashes, and it
/// percent-decodes once before checking for `.`/`..` segments — so the client
/// must encode non-ASCII, spaces, `%`, `?` and `#`, while **never** normalising
/// `..` (the desktop owns path judgement; rewriting a path can turn a signed
/// URL or relative path into something else).
class RelayPathCodec {
  const RelayPathCodec._();

  /// Returns a local rejection reason, or null when [path] is sendable.
  static String? validate(String path) {
    if (path.trim().isEmpty) return 'empty';
    for (final unit in path.codeUnits) {
      if (unit < 0x20 || unit == 0x7f) return 'control_char';
    }
    return null;
  }

  /// Percent-encodes only what the relay would reject or misparse; `/` stays a
  /// separator and every other printable ASCII character stays verbatim.
  static String encode(String path) {
    final out = StringBuffer();
    for (final rune in path.runes) {
      if (rune == 0x2f) {
        out.write('/');
        continue;
      }
      if (rune == 0x20) {
        out.write('%20');
        continue;
      }
      final needsEncoding =
          rune < 0x21 ||
          rune == 0x7f ||
          rune > 0x7e ||
          rune == 0x25 || // %
          rune == 0x3f || // ?
          rune == 0x23; // #
      if (!needsEncoding) {
        out.writeCharCode(rune);
        continue;
      }
      final bytes = utf8.encode(String.fromCharCode(rune));
      for (final byte in bytes) {
        out.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return out.toString();
  }

  /// `X-Relay-Path` value for a directory listing request.
  static String listPath(String directory, {bool includeHidden = false}) {
    final encoded = encode(directory);
    return includeHidden
        ? '$encoded?__tb_list=1&__tb_hidden=1'
        : '$encoded?__tb_list=1';
  }
}

/// An opened file response (`open()`).
class RemoteFileHandle {
  RemoteFileHandle._({
    required this.path,
    required this.statusCode,
    required this.contentType,
    required this.totalBytes,
    required this.rangeStart,
    required this.rangeEnd,
    required this._stream,
    this._request,
  });

  final String path;
  final int statusCode;

  /// Value of `content-type`, or `application/octet-stream` when absent.
  final String contentType;

  /// Full file size: `content-length` on `200`, the `/total` of
  /// `content-range` on `206`, `-1` when neither says.
  final int totalBytes;

  /// From `content-range` on a `206`; null otherwise.
  final int? rangeStart;
  final int? rangeEnd;

  final Stream<List<int>> _stream;
  final HttpClientRequest? _request;
  StreamSubscription<List<int>>? _subscription;
  bool _listened = false;

  bool get isText {
    final type = contentType.toLowerCase();
    return type.startsWith('text/') ||
        type.startsWith('application/json') ||
        type.startsWith('application/xml');
  }

  bool get isImage => contentType.toLowerCase().startsWith('image/');

  /// Single-subscription byte stream. Use [listen] so [cancel] can stop it.
  Stream<List<int>> get bytes => _stream;

  StreamSubscription<List<int>> listen(
    void Function(List<int> chunk) onData, {
    void Function()? onDone,
    void Function(Object, StackTrace)? onError,
    bool cancelOnError = true,
  }) {
    _listened = true;
    final subscription = _stream.listen(
      onData,
      onDone: onDone,
      onError: onError,
      cancelOnError: cancelOnError,
    );
    _subscription = subscription;
    return subscription;
  }

  /// Reads at most [maxBytes] of the body and cancels the rest of the stream.
  ///
  /// Used for the 64 KiB text preview: the handle is opened with a Range, and
  /// this puts a hard ceiling on what is kept in memory even if the desktop
  /// ignored the Range and sent the whole file.
  Future<Uint8List> readPrefix(int maxBytes) {
    final builder = BytesBuilder(copy: false);
    final completer = Completer<Uint8List>();
    late final StreamSubscription<List<int>> subscription;
    subscription = listen(
      (chunk) {
        final remaining = maxBytes - builder.length;
        if (remaining <= 0) {
          unawaited(subscription.cancel());
          if (!completer.isCompleted) completer.complete(builder.takeBytes());
          return;
        }
        if (chunk.length <= remaining) {
          builder.add(chunk);
        } else {
          builder.add(chunk.sublist(0, remaining));
          unawaited(subscription.cancel());
          if (!completer.isCompleted) completer.complete(builder.takeBytes());
        }
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(builder.takeBytes());
      },
      onError: (error, stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      },
    );
    return completer.future;
  }

  /// Cancels the active subscription (if any), closing the underlying socket.
  ///
  /// A handle that was opened but never listened to (for example the 64 KiB
  /// range probe for an image, which is discarded before the full download)
  /// has no subscription to cancel, so the request itself is aborted instead
  /// of leaving the `206` stream open on the connection.
  Future<void> cancel() async {
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      await subscription.cancel();
      return;
    }
    if (!_listened) {
      final request = _request;
      if (request != null) {
        try {
          request.abort();
        } on Object {
          // Already finished or aborted.
        }
      }
    }
  }
}

/// HTTP file tunnel: `GET {base}/relay/http?d={desktop}` with `Authorization`
/// and `X-Relay-Path`.
///
/// `d` is the Ingress consistent-hash key (same value as `/ws/phone?d=`) so
/// every request reaches the relay pod holding the desktop's WebSocket; the
/// target device itself still comes from the bearer ticket.
///
/// The phone never touches `relay.http.*` frames — those exist between the
/// relay and the desktop. From here it is ordinary HTTP: a streamed body, a
/// `Range` header, and the documented failure statuses. Built on `dart:io`
/// only, like the rest of the remote stack.
///
/// Auth: the ticket scoped to **this desktop** (`device_id = desktop id`,
/// `role = phone`), because the relay derives the target device from the
/// bearer ticket and there is no device field in the request. `phone_id` is
/// this phone's own id, sent on every phone ticket.
class RemoteFileTunnelClient {
  RemoteFileTunnelClient({
    required RelayTokenClient tokens,
    required RemoteTicketStore store,
    required String deviceId,
    HttpClient? httpClient,
    Future<String?> Function() platformToken = currentPlatformAccessToken,
    this.headTimeout = const Duration(seconds: 65),
    this.bodyIdleTimeout = const Duration(seconds: 30),
    this.maxAttempts = 5,
  }) : _tokens = tokens,
       _store = store,
       _deviceId = deviceId,
       _client = httpClient ?? HttpClient(),
       _platformToken = platformToken;

  final RelayTokenClient _tokens;
  final RemoteTicketStore _store;
  final String _deviceId;
  final HttpClient _client;
  final Future<String?> Function() _platformToken;

  /// The relay gives the desktop 60s to produce response headers (`504`
  /// afterwards), so our own ceiling sits just above that.
  final Duration headTimeout;

  /// Maximum silence between two body chunks. The relay drops malformed
  /// `relay.http.res.body` frames with only a WARN and keeps the sid open, so
  /// once response headers have been sent the HTTP body can stall forever if
  /// the desktop stops answering. Every body read therefore fails with a
  /// retryable [RemoteFileTunnelFailure.desktopTimeout] after this much idle
  /// time, and aborts the underlying connection.
  final Duration bodyIdleTimeout;

  /// Total attempts for [download], including the first.
  final int maxAttempts;

  final List<RemoteFileHandle> _opens = <RemoteFileHandle>[];
  bool _disposed = false;

  String get deviceId => _deviceId;

  /// Lists [path]. Order is preserved; hidden files are excluded unless
  /// [includeHidden].
  Future<RemoteDirListing> list(
    String path, {
    bool includeHidden = false,
  }) async {
    _throwIfDisposed();
    _requireValidPath(path);
    final headers = await _authHeaders();
    headers['accept'] = relayDirContentType;
    headers['x-relay-path'] = RelayPathCodec.listPath(
      path,
      includeHidden: includeHidden,
    );
    _TunnelResponse sent;
    try {
      sent = await _sendGet(headers);
    } on TimeoutException {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.desktopTimeout,
        statusCode: 504,
        code: 'upstream_timeout',
      );
    } on IOException {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.network,
      );
    }
    final response = sent.response;
    if (response.statusCode != 200) {
      final body = await _readBody(sent);
      throw _mapError(response.statusCode, body);
    }
    final String body;
    try {
      body = await utf8
          .decodeStream(_guardBody(response, sent.request))
          .timeout(headTimeout);
    } on TimeoutException {
      _abortQuietly(sent.request);
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.desktopTimeout,
        statusCode: 504,
        code: 'upstream_timeout',
      );
    } on IOException {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.network,
      );
    }
    return RemoteDirListing.parse(body, requestedPath: path);
  }

  /// Opens [path] for streaming. [from]/[to] are inclusive byte offsets, sent
  /// as `Range: bytes=from-to` (`to` omitted → open-ended).
  Future<RemoteFileHandle> open(String path, {int? from, int? to}) async {
    _throwIfDisposed();
    _requireValidPath(path);
    final headers = await _authHeaders();
    headers['x-relay-path'] = RelayPathCodec.encode(path);
    if (from != null || to != null) {
      final start = from ?? 0;
      headers['range'] = 'bytes=$start-${to ?? ''}';
    }
    _TunnelResponse sent;
    try {
      sent = await _sendGet(headers);
    } on TimeoutException {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.desktopTimeout,
        statusCode: 504,
        code: 'upstream_timeout',
      );
    } on IOException {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.network,
      );
    }
    final response = sent.response;
    if (response.statusCode != 200 && response.statusCode != 206) {
      final body = await _readBody(sent);
      throw _mapError(response.statusCode, body);
    }

    final range = _parseContentRange(response.headers.value('content-range'));
    final total = response.statusCode == 206
        ? (range?.total ?? -1)
        : (response.contentLength >= 0 ? response.contentLength : -1);
    final handle = RemoteFileHandle._(
      path: path,
      statusCode: response.statusCode,
      contentType:
          response.headers.value(HttpHeaders.contentTypeHeader) ??
          'application/octet-stream',
      totalBytes: total,
      rangeStart: range?.start,
      rangeEnd: range?.end,
      stream: _guardBody(response, sent.request),
      request: sent.request,
    );
    _pruneOpens();
    _opens.add(handle);
    return handle;
  }

  /// Streams [path] to [target], resuming with `Range` after a dropped stream.
  ///
  /// Bytes go straight to disk (never buffered whole), so a 10 MiB file is
  /// just a loop of chunks. If the stream dies midway — backgrounding, a
  /// network handover — the retry asks for `Range: bytes=<written>-` and only
  /// appends when the `206` `content-range` starts exactly at `<written>`;
  /// otherwise it restarts from zero instead of splicing a broken file.
  Future<void> download(
    String path,
    File target, {
    void Function(int received, int? total)? onProgress,
  }) async {
    _throwIfDisposed();
    _requireValidPath(path);

    final parent = target.parent;
    if (!await parent.exists()) await parent.create(recursive: true);

    var written = 0;
    var total = -1;
    late RemoteFileTunnelException lastError;
    var attempt = 0;

    while (true) {
      _throwIfDisposed();
      IOSink? sink;
      try {
        final headers = await _authHeaders();
        headers['x-relay-path'] = RelayPathCodec.encode(path);
        if (written > 0) headers['range'] = 'bytes=$written-';
        // A fresh token per attempt: access tickets live 300s, so a download
        // that outlives one resumes with a minted one instead of a 401.
        final sent = await _sendGet(headers);
        final response = sent.response;
        final status = response.statusCode;

        if (status == 416) {
          await _drainBody(sent);
          if (written == 0) {
            throw const RemoteFileTunnelException(
              kind: RemoteFileTunnelFailure.rangeNotSatisfiable,
              statusCode: 416,
            );
          }
          // Range beyond EOF: our offset is wrong, start over cleanly.
          written = 0;
          total = -1;
          attempt++;
          if (attempt >= maxAttempts) {
            throw const RemoteFileTunnelException(
              kind: RemoteFileTunnelFailure.rangeNotSatisfiable,
              statusCode: 416,
            );
          }
          continue;
        }

        if (status != 200 && status != 206) {
          final body = await _readBody(sent);
          throw _mapError(status, body);
        }

        final range = _parseContentRange(response.headers.value('content-range'));
        if (status == 206) {
          if (written > 0 && range?.start != written) {
            // The desktop answered a different range than asked: appending
            // here would corrupt the file. Drop it and refetch from zero.
            await _drainBody(sent);
            written = 0;
            total = -1;
            attempt++;
            if (attempt >= maxAttempts) {
              throw const RemoteFileTunnelException(
                kind: RemoteFileTunnelFailure.malformed,
                message: 'content-range did not match requested offset',
              );
            }
            continue;
          }
          total = range?.total ?? total;
        } else {
          // `200` to a ranged request means the range was ignored: restart,
          // never append a full body onto a partial file.
          if (written > 0) written = 0;
          total = response.contentLength >= 0 ? response.contentLength : -1;
        }

        sink = target.openWrite(
          mode: written == 0 ? FileMode.write : FileMode.append,
        );
        final activeSink = sink;
        try {
          await for (final chunk in _guardBody(response, sent.request)) {
            _throwIfDisposed();
            activeSink.add(chunk);
            written += chunk.length;
            onProgress?.call(written, total);
          }
          await activeSink.flush();
          await activeSink.close();
          sink = null;
        } on Object {
          // Close/flush what did land, then use the real file length as the
          // resume offset: buffered bytes that never reached disk must not be
          // counted as "already downloaded".
          try {
            await activeSink.close();
          } on Object {
            // The socket error is the interesting one; keep it.
          }
          rethrow;
        }
        onProgress?.call(written, total);
        return;
      } on RemoteFileTunnelException catch (error) {
        lastError = error;
        if (!error.retryable) rethrow;
      } on TimeoutException {
        lastError = const RemoteFileTunnelException(
          kind: RemoteFileTunnelFailure.desktopTimeout,
          statusCode: 504,
          code: 'upstream_timeout',
        );
      } on Exception catch (error) {
        lastError = RemoteFileTunnelException(
          kind: RemoteFileTunnelFailure.network,
          message: error.runtimeType.toString(),
        );
      }

      _throwIfDisposed();
      if (await target.exists()) {
        written = await target.length();
      } else {
        written = 0;
      }
      attempt++;
      if (attempt >= maxAttempts) throw lastError;
      await Future<void>.delayed(_retryDelay(lastError, attempt - 1));
    }
  }

  /// Cancels every in-flight [`open`] handle and closes the HTTP client, so a
  /// page leaving does not keep downloading.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final handles = List<RemoteFileHandle>.of(_opens);
    _opens.clear();
    for (final handle in handles) {
      try {
        await handle.cancel();
      } on Object {
        // Best-effort teardown.
      }
    }
    _client.close(force: true);
  }

  // --- internals -----------------------------------------------------------

  Future<_TunnelResponse> _sendGet(Map<String, String> headers) async {
    final request = await _client
        .getUrl(RelayEndpoints.fileTunnelUri(_tokens.baseUri, _deviceId))
        .timeout(headTimeout);
    headers.forEach(request.headers.set);
    try {
      final response = await request.close().timeout(headTimeout);
      return _TunnelResponse(request, response);
    } on TimeoutException {
      _abortQuietly(request);
      rethrow;
    }
  }

  /// Wraps a response body with an idle timeout and aborts the request when it
  /// fires, so a stalled body never keeps the UI spinning nor leaks a socket.
  Stream<List<int>> _guardBody(
    HttpClientResponse response,
    HttpClientRequest request,
  ) {
    final idle = bodyIdleTimeout;
    late StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    Timer? idleTimer;
    var timedOut = false;

    void cancelTimer() {
      idleTimer?.cancel();
      idleTimer = null;
    }

    void armTimer() {
      cancelTimer();
      idleTimer = Timer(idle, () {
        if (timedOut || controller.isClosed) return;
        timedOut = true;
        cancelTimer();
        final active = subscription;
        subscription = null;
        unawaited(active?.cancel());
        _abortQuietly(request);
        controller.addError(
          const RemoteFileTunnelException(
            kind: RemoteFileTunnelFailure.desktopTimeout,
            statusCode: 504,
            code: 'upstream_timeout',
          ),
        );
        unawaited(controller.close());
      });
    }

    controller = StreamController<List<int>>(
      onListen: () {
        armTimer();
        subscription = response.listen(
          (chunk) {
            if (timedOut) return;
            armTimer();
            controller.add(chunk);
          },
          onError: (Object error, StackTrace stackTrace) {
            if (timedOut) return;
            cancelTimer();
            subscription = null;
            controller.addError(error, stackTrace);
          },
          onDone: () {
            if (timedOut) return;
            cancelTimer();
            subscription = null;
            unawaited(controller.close());
          },
        );
      },
      onCancel: () async {
        cancelTimer();
        final active = subscription;
        subscription = null;
        if (active != null) {
          try {
            await active.cancel();
          } on Object {
            // Best effort while tearing down.
          }
        }
      },
    );
    return controller.stream;
  }

  Future<void> _drainBody(_TunnelResponse sent) async {
    try {
      await sent.response.drain<void>().timeout(bodyIdleTimeout);
    } on TimeoutException {
      _abortQuietly(sent.request);
      rethrow;
    }
  }

  static void _abortQuietly(HttpClientRequest request) {
    try {
      request.abort();
    } on Object {
      // Already closed/aborted.
    }
  }

  void _throwIfDisposed() {
    if (_disposed) {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.cancelled,
      );
    }
  }

  void _requireValidPath(String path) {
    final reason = RelayPathCodec.validate(path);
    if (reason == null) return;
    if (reason == 'empty') {
      throw const RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.invalidPath,
        code: 'invalid_relay_path',
        message: 'path is empty',
      );
    }
    throw RemoteFileTunnelException(
      kind: RemoteFileTunnelFailure.invalidPath,
      code: 'invalid_relay_path',
      message: reason,
    );
  }

  Future<Map<String, String>> _authHeaders() async {
    final phoneId = await _store.phoneDeviceId();
    final cached = _store.load(_deviceId, role: 'phone');
    final ticket = await _tokens.ensureFresh(
      deviceId: _deviceId,
      cached: cached,
      role: 'phone',
      phoneId: phoneId,
      platformToken: _platformToken,
    );
    if (cached == null || cached.accessToken != ticket.accessToken) {
      await _store.save(ticket);
    }
    return <String, String>{'authorization': 'Bearer ${ticket.accessToken}'};
  }

  void _pruneOpens() {
    if (_opens.length > 8) _opens.removeRange(0, _opens.length - 8);
  }

  /// Reads a (small) error body: the tunnel's error JSON, if any.
  static Future<String> _readBody(_TunnelResponse sent) async {
    try {
      return await utf8
          .decodeStream(sent.response)
          .timeout(const Duration(seconds: 5));
    } on TimeoutException {
      _abortQuietly(sent.request);
      return '';
    } on Object {
      return '';
    }
  }

  static Duration _retryDelay(RemoteFileTunnelException error, int attempt) {
    final step = attempt < 0 ? 0 : (attempt > 3 ? 3 : attempt);
    if (error.kind == RemoteFileTunnelFailure.busy) {
      // 503: the relay's queue for this desktop is full — 1s / 2s / 4s.
      final shift = step > 2 ? 2 : step;
      return Duration(seconds: 1 << shift);
    }
    // Transport drop / 504: come back promptly, then ease off.
    final millis = step == 0 ? 500 : (500 * (1 << step));
    return Duration(milliseconds: millis);
  }

  static _ContentRange? _parseContentRange(String? header) {
    if (header == null || header.isEmpty) return null;
    // `bytes <start>-<end>/<total>` (a `*/total` unsatisfied form has no
    // usable start and is treated as absent).
    final match = RegExp(
      r'^\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*$',
      caseSensitive: false,
    ).firstMatch(header);
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    if (start == null || end == null || end < start) return null;
    final total = match.group(3) == '*' ? null : int.tryParse(match.group(3)!);
    return _ContentRange(start, end, total);
  }

  static RemoteFileTunnelException _mapError(int status, String body) {
    String code = '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['code'] is String) {
        code = decoded['code'] as String;
      }
    } on FormatException {
      // Non-JSON error body (a gateway page): status alone decides.
    }
    FlutterLogger.log(
      'file tunnel http $status code=$code',
      tag: 'RemoteRelay',
    );
    return switch (status) {
      400 => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.invalidPath,
        statusCode: 400,
        code: code.isEmpty ? 'invalid_relay_path' : code,
      ),
      413 => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.tooLarge,
        statusCode: 413,
        code: code.isEmpty ? 'response_too_large' : code,
      ),
      416 => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.rangeNotSatisfiable,
        statusCode: 416,
        code: code,
      ),
      502 => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.unreachable,
        statusCode: 502,
        code: code,
      ),
      503 => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.busy,
        statusCode: 503,
        code: code,
      ),
      504 => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.desktopTimeout,
        statusCode: 504,
        code: code,
      ),
      401 || 403 => code == 'pairing_revoked'
          ? RemoteFileTunnelException(
              kind: RemoteFileTunnelFailure.pairingRevoked,
              statusCode: status,
              code: code,
            )
          : RemoteFileTunnelException(
              kind: RemoteFileTunnelFailure.unauthorized,
              statusCode: status,
              code: code,
            ),
      _ => RemoteFileTunnelException(
        kind: RemoteFileTunnelFailure.malformed,
        statusCode: status,
        code: code,
      ),
    };
  }
}

class _TunnelResponse {
  const _TunnelResponse(this.request, this.response);

  final HttpClientRequest request;
  final HttpClientResponse response;
}

class _ContentRange {
  const _ContentRange(this.start, this.end, this.total);

  final int start;
  final int end;
  final int? total;
}
