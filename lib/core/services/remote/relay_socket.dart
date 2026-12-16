import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A connected relay socket, reduced to what the connection layer needs.
///
/// This abstraction exists so the state machine can be tested without a relay
/// (and so a Web build could swap in another transport later without touching
/// business code). Nothing here parses relay business frames.
abstract class RelaySocket {
  /// Text frames only. Business frames arrive verbatim, encoded JSON included.
  Stream<String> get messages;

  /// Completes once the peer or the OS closed the socket.
  Future<RelaySocketClose> get closed;

  /// What the handshake actually negotiated.
  ///
  /// The relay accepts a missing `Sec-WebSocket-Protocol` and assumes
  /// `relay.v1`, so this must be checked against
  /// [RelayProtocol.subprotocol] rather than assumed from a successful connect.
  String? get negotiatedProtocol;

  /// Sends one text frame.
  void send(String frame);

  Future<void> close([int? code, String? reason]);
}

/// How a socket ended.
class RelaySocketClose {
  const RelaySocketClose({this.code, this.reason});

  /// WebSocket close code, or null when the transport died without one.
  final int? code;
  final String? reason;

  @override
  String toString() => 'RelaySocketClose(code: $code, reason: $reason)';
}

/// Injection point for [WebSocket.connect].
///
/// The only place in the app that may dial a relay socket is
/// [connectIoRelaySocket]; everything else takes this typedef.
typedef RelaySocketConnector =
    Future<RelaySocket> Function(
      Uri uri, {
      Map<String, String> headers,
      Iterable<String> protocols,
    });

/// `dart:io` implementation — the app is Android-only for M1, and this keeps
/// custom handshake headers and subprotocols in one call.
///
/// Note: `dart:io` does not support Web, which is why the connector is injected
/// rather than called directly from the connection layer.
Future<RelaySocket> connectIoRelaySocket(
  Uri uri, {
  Map<String, String> headers = const <String, String>{},
  Iterable<String> protocols = const <String>[],
}) async {
  final socket = await WebSocket.connect(
    uri.toString(),
    headers: headers,
    protocols: protocols,
  );
  return IoRelaySocket(socket);
}

/// [RelaySocket] over a `dart:io` [WebSocket].
class IoRelaySocket implements RelaySocket {
  IoRelaySocket(this._socket) {
    _subscription = _socket.listen(
      _handleData,
      onError: _handleError,
      onDone: _handleDone,
      cancelOnError: false,
    );
  }

  final WebSocket _socket;
  late final StreamSubscription<dynamic> _subscription;
  final StreamController<String> _messages =
      StreamController<String>.broadcast();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<RelaySocketClose> get closed => _closed.future;

  @override
  String? get negotiatedProtocol => _socket.protocol;

  @override
  void send(String frame) {
    if (_closed.isCompleted) return;
    _socket.add(frame);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (_closed.isCompleted) return;
    try {
      await _socket.close(code, reason);
    } on Object {
      // Closing an already-broken socket throws; the close event is what
      // matters and it is delivered through onDone.
    }
  }

  void _handleData(dynamic data) {
    if (data is String) {
      if (!_messages.isClosed) _messages.add(data);
      return;
    }
    if (data is List<int>) {
      // The relay only sends text. Decode rather than drop so a stray binary
      // frame shows up as a parse failure instead of a silent gap.
      if (!_messages.isClosed) {
        _messages.add(utf8.decode(data, allowMalformed: true));
      }
    }
  }

  void _handleError(Object error, StackTrace stackTrace) {
    _complete();
  }

  void _handleDone() {
    _complete();
  }

  void _complete() {
    if (!_closed.isCompleted) {
      _closed.complete(
        RelaySocketClose(code: _socket.closeCode, reason: _socket.closeReason),
      );
    }
    unawaited(_subscription.cancel());
    if (!_messages.isClosed) _messages.close();
  }
}
