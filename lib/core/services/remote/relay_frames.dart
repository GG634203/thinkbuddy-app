import 'dart:convert';

/// Frame names and protocol constants that appear on the wire.
///
/// Every literal frame name lives here and nowhere else: a rename that misses
/// one call site fails at runtime as a silently ignored frame, not as a
/// compile error.
///
/// Two naming traps this file exists to keep straight:
/// * `stream_event` is **not** a `type` value. The frame's `type` is the event
///   type (`content`, `done`, …); the envelope is identified by its shape.
///   There is no `turn_done` frame — `stream_event{type:"done"}` ends a turn.
/// * `relay.*` is a reserved namespace. The phone may not send any of it
///   (`PHONE_MAY_SEND = Set.of()` upstream); doing so is answered with `1008`.
class RelayFrameTypes {
  const RelayFrameTypes._();

  // Relay -> client.
  static const String hello = 'relay.hello';
  static const String presence = 'relay.presence';
  static const String error = 'relay.error';
  static const String slowConsumer = 'relay.slow_consumer';

  /// Namespace reserved for the relay. Business frames must never start with it.
  static const String reservedPrefix = 'relay.';

  // Client -> desktop (business, forwarded byte-for-byte).
  static const String startTurn = 'start_turn';
  static const String subscribeTurn = 'subscribe_turn';
  static const String cancelTurn = 'cancel_turn';

  /// Desktop -> phone (business).
  static const String commandAck = 'command_ack';
  static const String protocolError = 'protocol_error';
  static const String pong = 'pong';
  static const String activeTurnInfo = 'active_turn_info';

  /// `stream_event.type` values the phone actually branches on.
  static const String eventDone = 'done';
  static const String eventContent = 'content';
}

/// Protocol version and WebSocket subprotocol.
///
/// [subprotocol] must also be sent as `Sec-WebSocket-Protocol` and confirmed on
/// the handshake response: the relay silently assumes `relay.v1` when the
/// header is missing, so a successful connect proves nothing.
class RelayProtocol {
  const RelayProtocol._();

  static const String version = '2.0';
  static const String subprotocol = 'relay.v1';

  /// `after_seq` is exclusive: `after_seq = N` means "I have N, start at N+1".
  /// Sending an inclusive value re-renders one line on every reconnect.
  static const int firstSeq = 1;
}

/// A frame the relay itself originated.
///
/// Business frames are deliberately *not* modelled here: they are handed to
/// the turn layer as their original string, which keeps the desktop's field
/// names intact and saves one encode/decode per token.
sealed class RelayControlFrame {
  const RelayControlFrame({required this.json});

  /// The decoded frame, kept for diagnostics and for fields M2 will add.
  final Map<String, dynamic> json;

  /// Returns null for anything that is not a `relay.*` frame — including
  /// malformed JSON and business frames, which must keep flowing untouched.
  static RelayControlFrame? tryParse(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('{') || !_relayTypeMarker.hasMatch(trimmed)) {
      return null;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final type = decoded['type'];
    if (type is! String || !type.startsWith(RelayFrameTypes.reservedPrefix)) {
      return null;
    }
    return switch (type) {
      RelayFrameTypes.hello => RelayHelloFrame(
        json: decoded,
        pod: _string(decoded, 'pod'),
        connId: _string(decoded, 'conn_id'),
        serverTime: _int(decoded, 'server_time'),
      ),
      RelayFrameTypes.presence => RelayPresenceFrame(
        json: decoded,
        online: decoded['online'] == true,
        pod: _string(decoded, 'pod'),
        ts: _int(decoded, 'ts'),
      ),
      RelayFrameTypes.error => RelayErrorFrame(
        json: decoded,
        code: _string(decoded, 'code'),
        detail: _string(decoded, 'detail'),
      ),
      RelayFrameTypes.slowConsumer => RelaySlowConsumerFrame(
        json: decoded,
        code: _string(decoded, 'code'),
        detail: _string(decoded, 'detail'),
        droppedFrames: _int(decoded, 'dropped_frames'),
        droppedBytes: _int(decoded, 'dropped_bytes'),
      ),
      _ => RelayUnknownControlFrame(json: decoded, type: type),
    };
  }

  static final RegExp _relayTypeMarker = RegExp(r'"type"\s*:\s*"relay\.');

  static String _string(Map<String, dynamic> json, String key) {
    final value = json[key];
    return value is String ? value : '';
  }

  static int _int(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is int) return value;
    if (value is num) return value.toInt();
    return 0;
  }
}

/// Sent first on a healthy connection — but not guaranteed to arrive at all.
///
/// Three upstream paths skip it (rejected handshake, phone slots full, enqueue
/// failure), which is why "socket open" and "ready" are separate states.
/// [serverTime] is epoch **seconds**.
final class RelayHelloFrame extends RelayControlFrame {
  const RelayHelloFrame({
    required super.json,
    required this.pod,
    required this.connId,
    required this.serverTime,
  });

  final String pod;
  final String connId;
  final int serverTime;
}

/// Online/offline of the paired desktop.
///
/// `online: false` still carries the last pod that saw the device, never null.
final class RelayPresenceFrame extends RelayControlFrame {
  const RelayPresenceFrame({
    required super.json,
    required this.online,
    required this.pod,
    required this.ts,
  });

  final bool online;
  final String pod;

  /// Epoch seconds.
  final int ts;
}

/// One frame failed to reach the peer. The connection stays up: this is not a
/// reason to reconnect.
final class RelayErrorFrame extends RelayControlFrame {
  const RelayErrorFrame({
    required super.json,
    required this.code,
    required this.detail,
  });

  final String code;
  final String detail;
}

/// The relay is about to drop us for reading too slowly; `1013` follows.
///
/// Reconciling must be done from `after_seq`, never from `dropped_*`: those are
/// diagnostics only, and the frames they describe are gone.
final class RelaySlowConsumerFrame extends RelayControlFrame {
  const RelaySlowConsumerFrame({
    required super.json,
    required this.code,
    required this.detail,
    required this.droppedFrames,
    required this.droppedBytes,
  });

  final String code;
  final String detail;
  final int droppedFrames;
  final int droppedBytes;
}

/// A `relay.*` frame this build does not know (for example one added in M2).
///
/// Kept rather than dropped so it can be logged once; newer frames must not
/// break an older client.
final class RelayUnknownControlFrame extends RelayControlFrame {
  const RelayUnknownControlFrame({required super.json, required this.type});

  final String type;
}
