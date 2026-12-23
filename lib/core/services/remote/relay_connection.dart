import 'dart:async';

import 'package:flutter/foundation.dart';

import 'relay_frames.dart';
import 'relay_socket.dart';

/// Where the relay connection currently is.
///
/// [transportOpen] and [ready] are deliberately distinct: the TCP/TLS/WS
/// handshake can succeed while `relay.hello` never arrives (phone slots full,
/// rejected handshake, enqueue failure). Frames sent in [transportOpen] are
/// queued upstream with no subscriber and are lost, so only [ready] may send
/// business frames.
enum RemoteConnState {
  idle,
  resolvingTicket,
  dialing,
  transportOpen,
  ready,
  draining,
  backoff,
  blocked,

  /// This attempt failed (no hello in time, dial error, `relay.error` first).
  /// A retry is normally already scheduled — see [RelayConnection].
  failed,
}

/// What to do after a socket closes, derived from the close code alone.
enum RelayCloseAction {
  /// `1001`: the server is going elsewhere (graceful shutdown). Waiting only
  /// makes the user wait longer, so reconnect immediately.
  reconnectNow,

  /// `1011` / transport death: retry after the normal backoff.
  reconnectWithBackoff,

  /// `1013`: the relay says we read too slowly. Immediate retry is a second
  /// suicide, so the delay is also lengthened.
  reconnectWithExtendedBackoff,

  /// Give up until the user acts (`1000`, `1002`, `1008`, `1009`, `4001`).
  stop,

  /// `4003`: the pairing is gone. Do not reconnect and do not mint a new
  /// ticket — the user has to reconnect.
  stopAndRepairPairing,

  /// `4004`: the desktop's 「允许移动设备远程连接」 switch is off. The pair
  /// itself is intact: do not reconnect, do not clear the pairing, and let the
  /// UI explain "电脑未开启远程连接".
  stopAndMarkRemoteDisabled,

  /// `4029`: this desktop already has its maximum number of phones. Nothing
  /// may be sent, or the relay access log shows requests we promised not to
  /// make.
  block,
}

/// Close code -> action. One table, one place: scattering `if (code == …)`
/// through the state machine is how "reconnect on everything" bugs happen.
class RelayClosePolicy {
  const RelayClosePolicy._();

  static RelayCloseAction actionFor(int? code) => switch (code) {
    1001 => RelayCloseAction.reconnectNow,
    1011 => RelayCloseAction.reconnectWithBackoff,
    1013 => RelayCloseAction.reconnectWithExtendedBackoff,
    1000 => RelayCloseAction.stop,
    1002 => RelayCloseAction.stop,
    1008 => RelayCloseAction.stop,
    1009 => RelayCloseAction.stop,
    4001 => RelayCloseAction.stop,
    4003 => RelayCloseAction.stopAndRepairPairing,
    4004 => RelayCloseAction.stopAndMarkRemoteDisabled,
    4029 => RelayCloseAction.block,
    // 1006 is what the local side reports when the network vanishes (airplane
    // mode, Wi-Fi handover). That is exactly the case M1 must resume from.
    1006 => RelayCloseAction.reconnectWithBackoff,
    // No code at all: treat as a transport failure, not as a policy decision.
    null => RelayCloseAction.reconnectWithBackoff,
    _ => RelayCloseAction.stop,
  };
}

/// Exponential backoff with two separate ceilings.
///
/// The ordinary ceiling (`max`, 8s) exists so a Wi-Fi-to-cellular handover or
/// ten seconds of airplane mode is followed by a reconnect within one airplane
/// window: 1, 2, 4, 8, 8, 8… — 8s is already the longest wait, not 16 or 30.
///
/// `1013` is a different sentence from the relay: "you read too slowly, slow
/// down". It keeps its own, much longer ceiling ([extendedMax], 60s) because
/// an immediate retry after a slow-consumer drop is a second suicide. Sharing
/// one ceiling between the two would either make recovery sluggish or make
/// overload worse; both numbers are deliberate.
class RelayBackoffPolicy {
  const RelayBackoffPolicy({
    this.initial = const Duration(seconds: 1),
    this.multiplier = 2,
    this.max = const Duration(seconds: 8),
    this.extendedMultiplier = 3,
    this.extendedMax = const Duration(seconds: 60),
  });

  final Duration initial;
  final double multiplier;

  /// Ceiling for transport failures (`1006`, `1011`, dial errors).
  final Duration max;

  /// Multiplier applied for `1013`.
  final double extendedMultiplier;

  /// Ceiling for `1013` overload backoff; deliberately not the same as [max].
  final Duration extendedMax;

  Duration delayForAttempt(int attempt, {bool extended = false}) {
    final exponent = attempt <= 0 ? 0 : attempt;
    final scaled = initial.inMilliseconds * _pow(multiplier, exponent);
    if (!extended) {
      return Duration(
        milliseconds: scaled > max.inMilliseconds
            ? max.inMilliseconds
            : scaled.round(),
      );
    }
    final stretched = (scaled * extendedMultiplier).round();
    return Duration(
      milliseconds: stretched > extendedMax.inMilliseconds
          ? extendedMax.inMilliseconds
          : stretched,
    );
  }

  static double _pow(double base, int exponent) {
    var result = 1.0;
    for (var i = 0; i < exponent; i++) {
      result *= base;
      if (result > 1e9) break;
    }
    return result;
  }
}

/// What [RelayConnection] needs to dial: a URL and a bearer token.
///
/// Resolving the ticket is part of the connection attempt, not a separate step
/// the caller performs, so a retry can never reuse an expired token.
class RelayTarget {
  const RelayTarget({required this.socketUri, required this.accessToken});

  final Uri socketUri;
  final String accessToken;
}

typedef RelayTargetResolver = Future<RelayTarget> Function(String deviceId);

/// Drives one `/ws/phone` socket at a time: dial, wait for hello, read, and
/// decide whether a close is worth retrying.
///
/// Only one socket ever exists: every reconnect tears the previous one down
/// first, and late callbacks from a torn-down socket are ignored by identity.
class RelayConnection {
  RelayConnection({
    required RelayTargetResolver resolveTarget,
    required RelaySocketConnector connector,
    this.helloTimeout = defaultHelloTimeout,
    this.backoff = const RelayBackoffPolicy(),
    this.closeWaitTimeout = const Duration(seconds: 3),
    this.log,
  }) : _resolveTarget = resolveTarget,
       _connector = connector;

  /// `relay.hello` deadline, measured from [RemoteConnState.dialing].
  ///
  /// Do not confuse this with the 45s inbound-read timeout: they answer
  /// different questions and must not share a timer.
  static const Duration defaultHelloTimeout = Duration(seconds: 5);

  final RelayTargetResolver _resolveTarget;
  final RelaySocketConnector _connector;
  final Duration helloTimeout;
  final RelayBackoffPolicy backoff;

  /// Upper bound on waiting for `socket.closed` while tearing down, so a peer
  /// that never answers the close frame cannot stall a desktop switch forever.
  final Duration closeWaitTimeout;
  final void Function(String message)? log;

  final StreamController<RemoteConnState> _states =
      StreamController<RemoteConnState>.broadcast();
  final StreamController<String> _business =
      StreamController<String>.broadcast();
  final StreamController<RelayPresenceFrame> _presence =
      StreamController<RelayPresenceFrame>.broadcast();
  final StreamController<RelayControlFrame> _controls =
      StreamController<RelayControlFrame>.broadcast();
  final StreamController<RelayHelloFrame> _hellos =
      StreamController<RelayHelloFrame>.broadcast();

  RemoteConnState _state = RemoteConnState.idle;
  RelaySocket? _socket;
  StreamSubscription<String>? _messages;
  Timer? _helloTimer;
  Timer? _reconnectTimer;
  String? _deviceId;
  RelayHelloFrame? _hello;
  int _attempt = 0;
  int _generation = 0;

  /// Identity of the latest [_open] attempt. A superseded attempt may finish
  /// its `await` later, but it must not clear [_opening] or touch the state
  /// of the attempt that replaced it.
  int _openAttempt = 0;
  bool _opening = false;
  String? _openingDeviceId;
  bool _blocked = false;
  bool _pairingRevoked = false;
  bool _remoteDisabled = false;
  bool _disposed = false;

  /// Epoch seconds of the newest `relay.presence` applied to the current
  /// socket. The relay's javadoc defines `ts` as the client-side ordering key
  /// so a late/duplicate frame can never overwrite a newer online state.
  int _lastPresenceTs = 0;

  RemoteConnState get state => _state;

  Stream<RemoteConnState> get states => _states.stream;

  /// Business frames, verbatim, only while [RemoteConnState.ready].
  Stream<String> get businessFrames => _business.stream;

  /// `relay.presence` frames (online/offline of the paired desktop).
  Stream<RelayPresenceFrame> get presence => _presence.stream;

  /// Every `relay.*` frame except hello, for logging and error handling.
  Stream<RelayControlFrame> get controls => _controls.stream;

  /// Fires on every successful hello — the point at which a resume may be sent.
  Stream<RelayHelloFrame> get hellos => _hellos.stream;

  /// Last hello of this connection: `pod` is the only useful diagnostic in M1.
  RelayHelloFrame? get hello => _hello;

  /// True after `4029`. While blocked, no dial, no ticket exchange, no retry.
  bool get isBlocked => _blocked;

  /// True after `4003`: the pairing no longer exists, so the user must
  /// reconnect before any reconnect makes sense.
  bool get isPairingRevoked => _pairingRevoked;

  /// True after `4004` (or `relay.error{code:"remote_disabled"}`): the desktop
  /// has remote connections switched off. The pair is intact; only the user
  /// (or the desktop switching it back on) can unblock it.
  bool get isRemoteDisabled => _remoteDisabled;

  /// Dials [deviceId]. Safe to call repeatedly: an attempt already in flight
  /// wins, and a blocked connection refuses silently.
  ///
  /// A revoked pairing ([isPairingRevoked]) is **not** cleared here: `4003`
  /// means the desktop no longer has this pair, so a "retry" tap must stay a
  /// no-op on the network instead of silently hiding the "pair again" prompt.
  /// Only a successful re-pair or an unpair calls [clearPairingRevoked].
  Future<void> connect(String deviceId) async {
    if (_disposed) return;
    if (_blocked) {
      log?.call('relay: connect ignored, blocked by 4029');
      return;
    }
    if (_pairingRevoked) {
      log?.call('relay: connect ignored, pairing revoked (4003)');
      return;
    }
    if (_remoteDisabled) {
      log?.call('relay: connect ignored, remote disabled (4004)');
      return;
    }
    _deviceId = deviceId;
    await _open();
  }

  /// Clears [isPairingRevoked]. Called when the user reconnects or unpairs —
  /// never by [connect].
  void clearPairingRevoked() {
    if (!_pairingRevoked) return;
    _pairingRevoked = false;
    _attempt = 0;
    log?.call('relay: pairing-revoked flag cleared');
  }

  /// Clears [isRemoteDisabled]. Called when the desktop's switch is observed
  /// on again (retry after a device refresh) or after a fresh one-tap connect.
  void clearRemoteDisabled() {
    if (!_remoteDisabled) return;
    _remoteDisabled = false;
    _attempt = 0;
    log?.call('relay: remote-disabled flag cleared');
  }

  /// Marks remote connections as disabled without needing a `4004` close
  /// frame, e.g. when the relay sends `relay.error{code:"remote_disabled"}`.
  /// Same terminal shape as [markPairingRevoked]: idle, no retry timer, and
  /// `connect()` stays a network no-op until [clearRemoteDisabled].
  void markRemoteDisabled() {
    if (_remoteDisabled && _state == RemoteConnState.idle && _socket == null) {
      return;
    }
    _remoteDisabled = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _helloTimer?.cancel();
    _helloTimer = null;
    _generation++;
    _openAttempt++;
    _opening = false;
    _openingDeviceId = null;
    final socket = _socket;
    final messages = _messages;
    _socket = null;
    _messages = null;
    if (messages != null) {
      unawaited(messages.cancel().catchError((Object _) {}));
    }
    if (socket != null) {
      unawaited(_closeRevokedSocket(socket));
    }
    if (_state != RemoteConnState.idle) _setState(RemoteConnState.idle);
    log?.call('relay: remote-disabled flag set');
  }

  /// Marks the pairing as revoked without needing a `4003` close frame, e.g.
  /// when the relay sends `relay.error{code:"pairing_revoked"}` (the handshake
  /// for a revoked phone emits that frame first and then closes with 4003) or
  /// when the ticket exchange is rejected with 401/403 after the Keystore was
  /// wiped while Drift still holds the desktop row. Only a successful re-pair
  /// or an unpair clears the flag, exactly like the `4003` path.
  ///
  /// Any in-flight attempt and the current socket are torn down (late
  /// callbacks are ignored by identity/generation), so the state settles on
  /// [RemoteConnState.idle] with no retry timer instead of flipping to
  /// `failed` and re-dialling.
  void markPairingRevoked() {
    if (_pairingRevoked && _state == RemoteConnState.idle && _socket == null) {
      return;
    }
    _pairingRevoked = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _helloTimer?.cancel();
    _helloTimer = null;
    _generation++;
    _openAttempt++;
    _opening = false;
    _openingDeviceId = null;
    final socket = _socket;
    final messages = _messages;
    _socket = null;
    _messages = null;
    if (messages != null) {
      // Detach without awaiting: `cancel()` called from inside `_onFrame`
      // completes only after that callback returns, and awaiting it would
      // stall the close and the next dial after a re-pair. Late frames are
      // already ignored by the `_socket` identity check in `_onFrame`.
      unawaited(messages.cancel().catchError((Object _) {}));
    }
    if (socket != null) {
      // `_socket` is null now, so the relay's own 4003 close that follows the
      // error frame is ignored by `_onClosed` (no retry, no state change).
      // The flag and idle state are already set synchronously below.
      unawaited(_closeRevokedSocket(socket));
    }
    if (_state != RemoteConnState.idle) _setState(RemoteConnState.idle);
    log?.call('relay: pairing-revoked flag set');
  }

  /// Closes a socket detached by [markPairingRevoked] without blocking or
  /// surfacing errors; closing is best-effort and never schedules a retry.
  Future<void> _closeRevokedSocket(RelaySocket socket) async {
    try {
      await socket.close(1000, 'client_teardown');
    } on Object {
      // Already closed or dying: nothing else to do.
    }
    try {
      await socket.closed.timeout(closeWaitTimeout);
    } on Object {
      log?.call(
        'relay: close did not finish within ${closeWaitTimeout.inSeconds}s',
      );
    }
  }

  /// Sends a business frame, verbatim.
  ///
  /// Returns false — and sends nothing — unless the connection is [ready].
  /// Frames written during [transportOpen] are queued upstream without a
  /// subscriber and are simply lost, so this is a correctness guard, not a
  /// convenience.
  bool send(String frame) {
    final socket = _socket;
    if (socket == null) return false;
    if (_state != RemoteConnState.ready && _state != RemoteConnState.draining) {
      log?.call('relay: dropped frame while ${_state.name}');
      return false;
    }
    socket.send(frame);
    return true;
  }

  /// User-initiated stop. No retry follows.
  Future<void> disconnect({int? code = 1000}) async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _attempt = 0;
    _generation++;
    // Supersede any in-flight `_open` too: a switch calls `disconnect()` and
    // immediately `connect(newDevice)`, and the new attempt must be allowed
    // to start instead of hitting the old attempt's `_opening` guard.
    _openAttempt++;
    _opening = false;
    _openingDeviceId = null;
    _lastPresenceTs = 0;
    await _teardownSocket(code: code);
    if (!_disposed) _setState(RemoteConnState.idle);
  }

  /// Clears [isBlocked] so the user can retry after freeing a phone slot.
  void clearBlock() {
    _blocked = false;
    _attempt = 0;
    if (_state == RemoteConnState.blocked) _setState(RemoteConnState.idle);
  }

  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _helloTimer?.cancel();
    unawaited(_teardownSocket(code: 1000));
    unawaited(_states.close());
    unawaited(_business.close());
    unawaited(_presence.close());
    unawaited(_controls.close());
    unawaited(_hellos.close());
  }

  Future<void> _open() async {
    final deviceId = _deviceId;
    if (_disposed || _blocked || _pairingRevoked || _remoteDisabled) {
      return;
    }
    if (deviceId == null) return;
    // A duplicate dial for the desktop already being opened is a no-op. A
    // *different* desktop must supersede the in-flight attempt instead, so a
    // switch is never swallowed by the old attempt's `_opening` flag.
    if (_opening && _openingDeviceId == deviceId) return;
    // Every `_open` is a new attempt that supersedes any earlier one still
    // awaiting ticket resolution or dialling. The earlier attempt notices
    // `generation != _generation` and drops its result; it must never reset
    // [_opening], because that flag now belongs to this newer attempt.
    final attempt = ++_openAttempt;
    _opening = true;
    _openingDeviceId = deviceId;
    final generation = ++_generation;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _teardownSocket(code: 1000);

    _setState(RemoteConnState.resolvingTicket);
    _lastPresenceTs = 0;
    RelayTarget target;
    try {
      target = await _resolveTarget(deviceId);
    } on Object catch (error) {
      _finishOpening(attempt);
      if (generation != _generation || _disposed) return;
      log?.call('relay: ticket resolution failed: $error');
      _failAndRetry(RemoteConnState.failed, extended: false);
      return;
    }
    if (generation != _generation || _disposed || _blocked) {
      _finishOpening(attempt);
      return;
    }

    _setState(RemoteConnState.dialing);
    RelaySocket socket;
    try {
      socket = await _connector(
        target.socketUri,
        headers: <String, String>{
          'authorization': 'Bearer ${target.accessToken}',
        },
        protocols: const <String>[RelayProtocol.subprotocol],
      );
    } on Object catch (error) {
      _finishOpening(attempt);
      if (generation != _generation || _disposed) return;
      log?.call('relay: dial failed: $error');
      _failAndRetry(RemoteConnState.failed, extended: false);
      return;
    }
    _finishOpening(attempt);
    if (generation != _generation || _disposed || _blocked) {
      // A newer attempt or a 4029 arrived while dialling: drop this socket.
      unawaited(socket.close(1000, 'superseded'));
      return;
    }

    // The relay accepts a missing `Sec-WebSocket-Protocol` and assumes
    // `relay.v1`, and its Spring handler does not echo the header even when the
    // client sends it — so `null` is the normal answer today, not a failure.
    // A *different* protocol, however, means the peer will encode frames by
    // other rules, and reading that as "connected" hides the mismatch until the
    // first frame fails to parse.
    final negotiated = socket.negotiatedProtocol;
    if (negotiated != null && negotiated != RelayProtocol.subprotocol) {
      log?.call(
        'relay: subprotocol "$negotiated" is not ${RelayProtocol.subprotocol}; '
        'giving up (not a transport problem, so no retry)',
      );
      unawaited(socket.close(1002, 'subprotocol_mismatch'));
      _setState(RemoteConnState.failed);
      return;
    }

    _socket = socket;
    _hello = null;
    _messages = socket.messages.listen((raw) => _onFrame(raw, socket));
    unawaited(socket.closed.then((close) => _onClosed(close, socket)));
    _setState(RemoteConnState.transportOpen);

    _helloTimer?.cancel();
    _helloTimer = Timer(helloTimeout, () => _onHelloTimeout(socket));
  }

  void _onFrame(String raw, RelaySocket socket) {
    if (!identical(socket, _socket)) return;
    final control = RelayControlFrame.tryParse(raw);
    if (control == null) {
      // Business frame: forwarded untouched, only once the turn layer may send
      // and receive on a live session.
      if (_state == RemoteConnState.ready ||
          _state == RemoteConnState.draining) {
        if (!_business.isClosed) _business.add(raw);
      }
      return;
    }

    switch (control) {
      case RelayHelloFrame():
        _hello = control;
        _helloTimer?.cancel();
        _helloTimer = null;
        _attempt = 0;
        _setState(RemoteConnState.ready);
        if (!_hellos.isClosed) _hellos.add(control);
      case RelayPresenceFrame():
        // `ts == 0` is accepted (older relays / fixtures): it still flips the
        // state but never advances the ordering watermark.
        if (control.ts > 0 && control.ts < _lastPresenceTs) {
          log?.call(
            'relay: dropping stale presence online=${control.online} '
            'ts=${control.ts} < ${_lastPresenceTs}',
          );
          return;
        }
        if (control.ts > 0) _lastPresenceTs = control.ts;
        if (!_presence.isClosed) _presence.add(control);
        if (_state == RemoteConnState.ready && !control.online) {
          _setState(RemoteConnState.draining);
        } else if (_state == RemoteConnState.draining && control.online) {
          _setState(RemoteConnState.ready);
        }
      case RelayErrorFrame():
        if (!_controls.isClosed) _controls.add(control);
        if (control.code == 'pairing_revoked') {
          // Terminal in every state: the relay says this pair is gone, so
          // waiting, retrying or falling into backoff is pointless. (The
          // relay sends this frame and then closes with 4003; handling it
          // here means revocation never depends on the close arriving after
          // `_onFrame` has already torn the socket down.)
          log?.call('relay: pairing revoked (relay.error)');
          markPairingRevoked();
        } else if (control.code == 'remote_disabled') {
          log?.call('relay: remote disabled (relay.error)');
          markRemoteDisabled();
        } else if (_state == RemoteConnState.transportOpen) {
          // A relay.error before hello is one of the documented ways to never
          // get a hello; waiting for the timeout would add 5s to the failure.
          log?.call('relay: error before hello: ${control.code}');
          _handleFailure(socket, 'relay_error:${control.code}');
        }
      case RelaySlowConsumerFrame():
        if (!_controls.isClosed) _controls.add(control);
        log?.call(
          'relay: slow consumer, ${control.droppedFrames} frames dropped; '
          '1013 is coming',
        );
      case RelayUnknownControlFrame():
        if (!_controls.isClosed) _controls.add(control);
        log?.call('relay: unknown control frame ${control.type}');
    }
  }

  void _onHelloTimeout(RelaySocket socket) {
    if (!identical(socket, _socket)) return;
    if (_state != RemoteConnState.transportOpen) return;
    log?.call('relay: no hello within ${helloTimeout.inSeconds}s');
    _handleFailure(socket, 'hello_timeout');
  }

  void _handleFailure(RelaySocket socket, String reason) {
    if (!identical(socket, _socket)) return;
    _setState(RemoteConnState.failed);
    unawaited(_teardownSocket(code: 4000));
    _failAndRetry(RemoteConnState.failed, extended: false, reason: reason);
  }

  void _onClosed(RelaySocketClose close, RelaySocket socket) {
    if (!identical(socket, _socket)) return;
    _socket = null;
    unawaited(_messages?.cancel());
    _messages = null;
    _helloTimer?.cancel();
    _helloTimer = null;

    final action = RelayClosePolicy.actionFor(close.code);
    log?.call(
      'relay: closed code=${close.code} reason=${close.reason ?? ''} '
      'action=${action.name}',
    );

    switch (action) {
      case RelayCloseAction.reconnectNow:
        _attempt = 0;
        // No timer, no delay: a graceful shutdown means "come back now".
        unawaited(_open());
      case RelayCloseAction.reconnectWithBackoff:
        _scheduleRetry(extended: false, nextState: RemoteConnState.backoff);
      case RelayCloseAction.reconnectWithExtendedBackoff:
        _scheduleRetry(extended: true, nextState: RemoteConnState.backoff);
      case RelayCloseAction.stop:
        _setState(RemoteConnState.idle);
      case RelayCloseAction.stopAndRepairPairing:
        // Same terminal state as a `pairing_revoked` error frame: revoked,
        // idle, no retry timer.
        markPairingRevoked();
      case RelayCloseAction.stopAndMarkRemoteDisabled:
        markRemoteDisabled();
      case RelayCloseAction.block:
        _blocked = true;
        _reconnectTimer?.cancel();
        _reconnectTimer = null;
        _setState(RemoteConnState.blocked);
    }
  }

  void _failAndRetry(
    RemoteConnState failedState, {
    required bool extended,
    String? reason,
  }) {
    if (_disposed || _blocked || _pairingRevoked || _remoteDisabled) return;
    _setState(failedState);
    // Keeps [failedState] visible while the timer runs: the retry is pending,
    // but the user-facing fact is "this attempt failed", not "waiting".
    _scheduleRetry(extended: extended, nextState: null);
  }

  void _scheduleRetry({required bool extended, RemoteConnState? nextState}) {
    if (_disposed || _blocked || _pairingRevoked || _remoteDisabled) return;
    _reconnectTimer?.cancel();
    final delay = backoff.delayForAttempt(_attempt, extended: extended);
    _attempt++;
    if (nextState != null) _setState(nextState);
    log?.call('relay: retry in ${delay.inMilliseconds}ms');
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      unawaited(_open());
    });
  }

  /// Tears the current socket down and **waits for the close to finish**.
  ///
  /// Switching desktops relies on this ordering: the relay access log must show
  /// the old `/ws/phone` ended before the next one dials (concurrent sockets per
  /// account must peak at 1). `socket.close()` returning only means the close
  /// frame was handed to the transport, so the `closed` future is awaited too,
  /// with a short ceiling so a dead peer cannot block the next dial forever.
  Future<void> _teardownSocket({int? code}) async {
    final socket = _socket;
    _socket = null;
    _helloTimer?.cancel();
    _helloTimer = null;
    await _messages?.cancel();
    _messages = null;
    if (socket != null) {
      await socket.close(code, 'client_teardown');
      try {
        await socket.closed.timeout(closeWaitTimeout);
      } catch (_) {
        log?.call(
          'relay: close did not finish within ${closeWaitTimeout.inSeconds}s',
        );
      }
    }
  }

  void _finishOpening(int attempt) {
    if (attempt != _openAttempt) return;
    _opening = false;
    _openingDeviceId = null;
  }

  void _setState(RemoteConnState next) {
    if (_state == next) return;
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }
}

/// Kept for tests: asserts the default hello deadline is the contract's 5s.
@visibleForTesting
Duration get relayDefaultHelloTimeout => RelayConnection.defaultHelloTimeout;
