import 'dart:convert';

import 'relay_frames.dart';

/// Lenient numeric readers for `stream_event` fields.
///
/// A JSON round-trip through the relay can turn an integer into a double (and
/// vice versa), and `timestamp` genuinely is a float. Reading both shapes here
/// keeps a numeric surprise from dropping an entire event — which would look
/// like a missing token on the phone.
int? _int(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return null;
}

double? _double(Object? value) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  return null;
}

/// One `stream_event` from the desktop.
///
/// Only `type`, `timestamp` and `protocol_version` are required upstream; every
/// other field defaults to `""` / `{}` / `0`. `seq` and `turn_id` are the two
/// the phone must actually read — `seq` drives resume, `turn_id` is generated
/// by the desktop and cannot be invented here.
class RemoteStreamEvent {
  const RemoteStreamEvent({
    required this.type,
    required this.seq,
    required this.turnId,
    required this.sessionId,
    required this.content,
    required this.source,
    required this.stage,
    required this.timestamp,
    required this.metadata,
  });

  /// `content`, `thinking`, `stage_start`, `done`, …
  final String type;

  /// Starts at 1, +1 per event within one `turn_id`, never skipping.
  final int seq;

  final String turnId;
  final String sessionId;
  final String content;
  final String source;
  final String stage;

  /// Epoch **seconds**, as a float.
  final double timestamp;

  final Map<String, Object?> metadata;

  bool get isDone => type == RelayFrameTypes.eventDone;
  bool get hasContent => content.isNotEmpty;

  static RemoteStreamEvent? tryParse(Map<String, Object?> json) {
    final type = json['type'];
    if (type is! String || type.isEmpty) return null;
    return RemoteStreamEvent(
      type: type,
      seq: _int(json['seq']) ?? 0,
      turnId: json['turn_id'] is String ? json['turn_id'] as String : '',
      sessionId: json['session_id'] is String
          ? json['session_id'] as String
          : '',
      content: json['content'] is String ? json['content'] as String : '',
      source: json['source'] is String ? json['source'] as String : '',
      stage: json['stage'] is String ? json['stage'] as String : '',
      timestamp: _double(json['timestamp']) ?? 0,
      metadata: json['metadata'] is Map<String, Object?>
          ? json['metadata'] as Map<String, Object?>
          : const <String, Object?>{},
    );
  }
}

/// Anything the desktop sends back, after classification.
sealed class RemoteInboundFrame {
  const RemoteInboundFrame({required this.json});

  final Map<String, Object?> json;

  static RemoteInboundFrame? tryParse(String raw) {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, Object?>) return null;
    final type = decoded['type'];
    if (type is! String) return null;
    switch (type) {
      case RelayFrameTypes.commandAck:
        return RemoteCommandAckFrame(
          json: decoded,
          commandId: decoded['command_id'] is String
              ? decoded['command_id'] as String
              : '',
          commandType: decoded['command_type'] is String
              ? decoded['command_type'] as String
              : '',
          accepted: decoded['accepted'] == true,
          turnId: decoded['turn_id'] is String
              ? decoded['turn_id'] as String
              : '',
          errorCode: decoded['error_code'] is String
              ? decoded['error_code'] as String
              : '',
          message: decoded['message'] is String
              ? decoded['message'] as String
              : '',
        );
      case RelayFrameTypes.protocolError:
        return RemoteProtocolErrorFrame(
          json: decoded,
          errorCode: decoded['error_code'] is String
              ? decoded['error_code'] as String
              : '',
          message: decoded['message'] is String
              ? decoded['message'] as String
              : '',
          retryable: decoded['retryable'] == true,
          clientSubmissionId: decoded['client_submission_id'] is String
              ? decoded['client_submission_id'] as String
              : '',
        );
      case RelayFrameTypes.pong:
        return RemotePongFrame(json: decoded);
      case RelayFrameTypes.activeTurnInfo:
        return RemoteActiveTurnInfoFrame(
          json: decoded,
          turnId: decoded['turn_id'] is String
              ? decoded['turn_id'] as String
              : '',
          status: decoded['status'] is String
              ? decoded['status'] as String
              : '',
        );
    }
    // `stream_event` carries no `type` of its own: the envelope is a JSON
    // object with `seq` + `turn_id`, and `type` is the *event* type.
    if (decoded.containsKey('seq') || decoded.containsKey('turn_id')) {
      final event = RemoteStreamEvent.tryParse(decoded);
      if (event != null) {
        return RemoteStreamEventFrame(json: decoded, event: event);
      }
    }
    return RemoteUnknownInboundFrame(json: decoded, type: type);
  }
}

final class RemoteStreamEventFrame extends RemoteInboundFrame {
  const RemoteStreamEventFrame({required super.json, required this.event});
  final RemoteStreamEvent event;
}

/// Acknowledgement for `cancel_turn` / `submit_user_reply` / `user_input`.
///
/// `start_turn` has no ack: its idempotency key is `client_submission_id`,
/// not `command_id`.
final class RemoteCommandAckFrame extends RemoteInboundFrame {
  const RemoteCommandAckFrame({
    required super.json,
    required this.commandId,
    required this.commandType,
    required this.accepted,
    required this.turnId,
    required this.errorCode,
    required this.message,
  });

  final String commandId;
  final String commandType;
  final bool accepted;
  final String turnId;
  final String errorCode;
  final String message;
}

/// Frame-level rejection from the desktop (`error_code` is the desktop's
/// vocabulary, not the relay's).
final class RemoteProtocolErrorFrame extends RemoteInboundFrame {
  const RemoteProtocolErrorFrame({
    required super.json,
    required this.errorCode,
    required this.message,
    required this.retryable,
    this.clientSubmissionId = '',
  });

  final String errorCode;
  final String message;
  final bool retryable;

  /// `client_submission_id` echoed by the desktop for a rejected `start_turn`.
  ///
  /// Empty from an older desktop: the caller then falls back to "render only
  /// while a submission is pending" instead of dropping the error.
  final String clientSubmissionId;
}

final class RemotePongFrame extends RemoteInboundFrame {
  const RemotePongFrame({required super.json});
}

final class RemoteActiveTurnInfoFrame extends RemoteInboundFrame {
  const RemoteActiveTurnInfoFrame({
    required super.json,
    required this.turnId,
    required this.status,
  });

  final String turnId;
  final String status;
}

final class RemoteUnknownInboundFrame extends RemoteInboundFrame {
  const RemoteUnknownInboundFrame({required super.json, required this.type});
  final String type;
}

/// Builds the business frames the phone is allowed to send, and tracks `seq`.
///
/// All three frames are `extra="forbid"` upstream: one extra key rejects the
/// whole frame, and the error reads as a validation failure that looks like the
/// desktop's fault. The key sets are therefore constructed in one place each
/// and asserted against `contract/*.json` in tests.
///
/// `after_seq` is exclusive: `after_seq = lastSeq` means "I have lastSeq, send
/// me lastSeq + 1". Implementing it inclusively duplicates one line on every
/// reconnect, silently.
class RemoteTurnClient {
  RemoteTurnClient({
    required this.send,
    this.onCursorChanged,
    String? sessionId,
    String? turnId,
    int lastSeq = 0,
  }) : _sessionId = sessionId,
       _turnId = turnId,
       _lastSeq = lastSeq;

  /// Hands a frame to the socket. Must only be called in `ready`.
  final void Function(String frame) send;

  /// Persist the resume point: `(turnId, sessionId, maxSeq)`.
  final void Function(String turnId, String? sessionId, int lastSeq)?
  onCursorChanged;

  String? _sessionId;
  String? _turnId;
  int _lastSeq;
  String? _lastSubmissionId;

  /// Session of the turn in flight, so the next message continues it.
  String? get sessionId => _sessionId;

  /// Desktop-generated id of the turn in flight; null until the first event.
  String? get turnId => _turnId;

  /// Largest `seq` received. This is exactly what resume sends.
  int get lastSeq => _lastSeq;

  /// Idempotency key of the last `start_turn`, reused when retrying it.
  String? get lastSubmissionId => _lastSubmissionId;

  /// `start_turn` for a fresh message.
  ///
  /// `turn_id` is absent on purpose: it does not exist yet, and sending one is
  /// rejected. Sending `subscribe_turn` here would also fail — its `turn_id` is
  /// mandatory and the desktop has not created the turn.
  String buildStartTurnFrame({
    required String content,
    required String clientSubmissionId,
    String? sessionId,
    String capability = 'chat',
  }) {
    return jsonEncode(<String, Object?>{
      'type': RelayFrameTypes.startTurn,
      'protocol_version': RelayProtocol.version,
      'content': content,
      'session_id': sessionId,
      'client_submission_id': clientSubmissionId,
      'capability': capability,
    });
  }

  void startTurn({
    required String content,
    required String clientSubmissionId,
    String? sessionId,
    String capability = 'chat',
  }) {
    _lastSubmissionId = clientSubmissionId;
    if (sessionId != null && sessionId.isNotEmpty) _sessionId = sessionId;
    // A new turn starts at 0 until the desktop's first event says otherwise.
    _lastSeq = 0;
    _turnId = null;
    send(
      buildStartTurnFrame(
        content: content,
        clientSubmissionId: clientSubmissionId,
        sessionId: sessionId,
        capability: capability,
      ),
    );
  }

  /// Sends a `start_turn` frame that was already serialised and stored in the
  /// outbox. The frame bytes go out verbatim — never rebuilt — so a replay
  /// after a crash carries the same `client_submission_id` and key order.
  void sendPreparedStart({
    required String frame,
    required String submissionId,
    String? sessionId,
  }) {
    _lastSubmissionId = submissionId;
    if (sessionId != null && sessionId.isNotEmpty) _sessionId = sessionId;
    _lastSeq = 0;
    _turnId = null;
    send(frame);
  }

  /// `subscribe_turn` — reconnect only.
  String buildSubscribeTurnFrame({
    required String turnId,
    required int afterSeq,
  }) {
    return jsonEncode(<String, Object?>{
      'type': RelayFrameTypes.subscribeTurn,
      'turn_id': turnId,
      'after_seq': afterSeq,
      'protocol_version': RelayProtocol.version,
    });
  }

  void subscribeTurn({required String turnId, required int afterSeq}) {
    _turnId = turnId;
    _lastSeq = afterSeq;
    send(buildSubscribeTurnFrame(turnId: turnId, afterSeq: afterSeq));
  }

  /// `cancel_turn` — the one command M1 needs an id for.
  String buildCancelTurnFrame({
    required String turnId,
    required String commandId,
  }) {
    return jsonEncode(<String, Object?>{
      'type': RelayFrameTypes.cancelTurn,
      'turn_id': turnId,
      'command_id': commandId,
      'protocol_version': RelayProtocol.version,
    });
  }

  void cancelTurn({required String turnId, required String commandId}) {
    send(buildCancelTurnFrame(turnId: turnId, commandId: commandId));
  }

  /// Resumes the turn stored locally after a reconnect or a restart.
  ///
  /// Returns false when there is nothing to resume (no turn id yet), in which
  /// case the caller must not send anything.
  bool resume({
    required String turnId,
    required int afterSeq,
    String? sessionId,
  }) {
    if (turnId.isEmpty) return false;
    if (sessionId != null && sessionId.isNotEmpty) _sessionId = sessionId;
    subscribeTurn(turnId: turnId, afterSeq: afterSeq);
    return true;
  }

  /// Classifies an inbound frame and advances the cursor.
  RemoteInboundFrame? handleFrame(String raw) {
    final frame = RemoteInboundFrame.tryParse(raw);
    if (frame is RemoteStreamEventFrame) {
      final event = frame.event;
      if (event.turnId.isNotEmpty) _turnId = event.turnId;
      if (event.sessionId.isNotEmpty) _sessionId = event.sessionId;
      if (event.seq > _lastSeq) {
        _lastSeq = event.seq;
        final turnId = _turnId;
        if (turnId != null && turnId.isNotEmpty) {
          onCursorChanged?.call(turnId, _sessionId, _lastSeq);
        }
      }
    }
    return frame;
  }

  /// Called when a turn is acknowledged as finished (`stream_event{type:done}`)
  /// or cancelled, so the next message opens a new turn.
  void endTurn() {
    _turnId = null;
    _lastSeq = 0;
  }
}
