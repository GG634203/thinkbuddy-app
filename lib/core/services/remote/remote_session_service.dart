import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../database/remote_repository.dart';
import '../../models/relay_ticket.dart';
import '../logging/flutter_logger.dart';
import '../mobile_background.dart';
import 'file_tunnel_client.dart';
import 'relay_connection.dart';
import 'relay_frames.dart';
import 'relay_socket.dart';
import 'relay_token_client.dart';
import 'remote_chat_message.dart';
import 'remote_devices_api.dart';
import 'remote_ticket_store.dart';
import 'turn_client.dart';

export 'remote_chat_message.dart';

/// Whether [next] should keep the Android foreground service alive (M4-a).
///
/// Everything between ticket resolution and draining is "still trying": a lock
/// screen that lands in `backoff` or `failed` mid-reconnect must not tear the
/// service down. Only an intentional stop (`idle`) or a hard block (`blocked`)
/// ends the remote-active period.
bool remoteActiveFor(RemoteConnState next) =>
    next != RemoteConnState.idle && next != RemoteConnState.blocked;

/// The single object the remote UI talks to.
///
/// Layering (bottom to top): [RelayTokenClient] mints tickets,
/// [RelayConnection] owns the socket and the reconnect policy,
/// [RemoteTurnClient] owns business frames and `seq`, and this class owns the
/// things that must outlive a socket: the transcript, the persisted cursor and
/// the pairing records.
class RemoteSessionService extends ChangeNotifier {
  RemoteSessionService({
    required RemoteRepository repository,
    required RemoteTicketStore ticketStore,
    required RelayTokenClient tokenClient,
    required Future<String?> Function() platformToken,
    RelaySocketConnector connector = connectIoRelaySocket,
    Duration helloTimeout = RelayConnection.defaultHelloTimeout,
    RelayBackoffPolicy backoff = const RelayBackoffPolicy(),
    Uuid? uuid,
    RelayTargetResolver? resolveTarget,
  }) : _repository = repository,
       _ticketStore = ticketStore,
       _tokenClient = tokenClient,
       _platformToken = platformToken,
       _uuid = uuid ?? const Uuid() {
    _connection = RelayConnection(
      // Tests inject a resolver so no ticket is minted and no HTTP happens;
      // production always goes through [_resolveTarget], where a retry cannot
      // reuse an expired token.
      resolveTarget: resolveTarget ?? _resolveTarget,
      connector: connector,
      helloTimeout: helloTimeout,
      backoff: backoff,
      log: _log,
    );
    _stateSub = _connection.states.listen(_onStateChanged);
    _helloSub = _connection.hellos.listen((_) => unawaited(_onReady()));
    _businessSub = _connection.businessFrames.listen(_onBusinessFrame);
    _controlSub = _connection.controls.listen(_onControlFrame);
    _presenceSub = _connection.presence.listen(_onPresence);
  }

  final RemoteRepository _repository;
  final RemoteTicketStore _ticketStore;
  final RelayTokenClient _tokenClient;
  final Future<String?> Function() _platformToken;
  final Uuid _uuid;

  late final RelayConnection _connection;
  late final StreamSubscription<RemoteConnState> _stateSub;
  late final StreamSubscription<RelayHelloFrame> _helloSub;
  late final StreamSubscription<String> _businessSub;
  late final StreamSubscription<RelayControlFrame> _controlSub;
  late final StreamSubscription<RelayPresenceFrame> _presenceSub;

  RemoteTurnClient? _turn;
  String? _activeDeviceId;
  String? _pendingSubmissionId;
  List<PairedDesktop> _desktops = const <PairedDesktop>[];
  final List<RemoteChatMessage> _messages = <RemoteChatMessage>[];
  /// Per-turn accumulation buffers, keyed by desktop `turn_id`.
  ///
  /// Kept beside [_messages] so appending a token is O(1) in a StringBuffer
  /// instead of rebuilding an ever-longer `String` (a single turn can carry
  /// thousands of `thinking` deltas). The immutable [RemoteChatMessage] is
  /// rebuilt from these buffers for the UI. The M1 transcript itself stays in
  /// memory only: Drift stores the resume cursor, not the conversation.
  final Map<String, _TurnAccumulator> _turns = <String, _TurnAccumulator>{};
  String? _lastError;
  bool _desktopOnline = false;
  bool _turnInFlight = false;
  bool _disposed = false;
  RemoteDevicesApi? _devicesApi;
  RemoteDevicesAvailability _devicesAvailability =
      RemoteDevicesAvailability.unknown;
  RemoteFileTunnelClient? _fileClient;
  Future<void>? _switchInFlight;
  String? _switchTarget;

  /// The one user-facing sentence for `4003`. Kept as a constant so the banner
  /// cannot silently change while the flag is still set.
  static const String repairMessage = '配对已失效，需要重新配对。';

  /// Protocol errors that mean "not now" rather than "never": the queued
  /// `start_turn` stays in the outbox and is replayed on the next `ready`.
  static const Set<String> _transientProtocolErrors = <String>{
    'coordination_unavailable',
    'desktop_busy',
    'desktop_unavailable',
    'temporarily_unavailable',
  };

  // --- exposed state -------------------------------------------------------

  List<PairedDesktop> get desktops =>
      List<PairedDesktop>.unmodifiable(_desktops);

  /// Mutable view of the transcript for the chat page; rebuilt on each notify.
  List<RemoteChatMessage> get messages =>
      List<RemoteChatMessage>.unmodifiable(_messages);

  RemoteConnState get state => _connection.state;

  /// Only a `ready` connection may send; the UI disables the composer otherwise.
  bool get canSend => state == RemoteConnState.ready && !_turnInFlight;

  bool get isBlocked => _connection.isBlocked;

  bool get needsRepairing => _connection.isPairingRevoked;

  bool get desktopOnline => _desktopOnline;

  String? get lastError => _lastError;

  /// `pod` from the last hello — the only relay diagnostic M1 shows.
  String? get pod => _connection.hello?.pod;

  /// Desktop whose turn is in flight.
  String? get activeDeviceId => _activeDeviceId;

  /// Whether the last `GET /relay/devices` could report presence.
  RemoteDevicesAvailability get devicesAvailability => _devicesAvailability;

  /// The active desktop's file-tunnel client while the files page is open.
  RemoteFileTunnelClient? get fileClient => _fileClient;

  /// True between [enterFileBrowsing] and [leaveFileBrowsing].
  bool get browsingFiles => _fileClient != null;

  // --- pairing -------------------------------------------------------------

  /// Verifies a 6-digit code and stores the resulting pair.
  ///
  /// Two tickets are minted because they authorise different things: one is
  /// scoped to this phone (used by `/relay/pairing/verify`), one to the desktop
  /// (used by `/ws/phone?d=<desktop>`). The relay answers `403` when a ticket
  /// is presented for the wrong device, so they cannot be shared.
  Future<PairedDesktop> pair({
    required String code,
    required String phoneLabel,
  }) async {
    final trimmed = code.trim();
    if (trimmed.length != 6 || int.tryParse(trimmed) == null) {
      throw const RelayPairingException('配对码应为 6 位数字');
    }
    final phoneId = await _ticketStore.phoneDeviceId();
    await _ticketStore.warmUp(phoneId);
    final platformToken = await _platformToken();
    if (platformToken == null || platformToken.isEmpty) {
      throw const RelayPairingException('未登录 ThinkBuddy 账号，无法配对');
    }

    final RelayTicket phoneTicket;
    try {
      phoneTicket = await _tokenClient.ensureFresh(
        deviceId: phoneId,
        cached: _ticketStore.load(phoneId),
        role: 'phone',
        // The relay requires every phone ticket to name the phone itself:
        // `device_id` alone cannot tell which of the 4 paired phones is asking.
        phoneId: phoneId,
        platformToken: () async => platformToken,
      );
    } on RelayHttpException catch (error) {
      throw _asPairingException(error, stage: '换票');
    }
    await _ticketStore.save(phoneTicket);

    final PairingReceipt receipt;
    try {
      receipt = await _tokenClient.verifyPairing(
        accessToken: phoneTicket.accessToken,
        code: trimmed,
        phoneLabel: phoneLabel,
      );
    } on RelayHttpException catch (error) {
      throw _asPairingException(error, stage: '配对');
    }

    // The desktop's own ticket, so `/ws/phone?d=<desktop>` can be dialled.
    // It is still a phone ticket (`role=phone`), so it carries the same
    // `phone_id` — only `device_id` differs (desktop id instead of ours).
    try {
      final desktopTicket = await _tokenClient.exchangePlatformToken(
        platformToken: platformToken,
        deviceId: receipt.deviceId,
        phoneId: phoneId,
      );
      await _ticketStore.save(desktopTicket);
    } on RelayHttpException catch (error) {
      throw _asPairingException(error, stage: '为电脑换票');
    }

    await _repository.upsertDesktop(
      deviceId: receipt.deviceId,
      // `pairing/verify` echoes this *phone's* label, not the desktop's name,
      // so there is nothing truthful to store yet: the row falls back to the
      // device id through [PairedDesktop.displayName] until the desktop
      // announces a name of its own (M2).
      name: '',
      platform: '',
      pairedAt: receipt.createdAt.millisecondsSinceEpoch == 0
          ? DateTime.now()
          : receipt.createdAt,
    );
    // A successful pairing is one of the two events allowed to clear the
    // `4003` flag (the other is unpairing): the user has done what the
    // "pair again" prompt asked for.
    _connection.clearPairingRevoked();
    if (_lastError == repairMessage) _lastError = null;
    await refreshDesktops();
    _log('paired with ${receipt.deviceId}, scopes=${receipt.scopes.join(",")}');
    return (await _repository.findDesktop(receipt.deviceId)) ??
        PairedDesktop(
          deviceId: receipt.deviceId,
          name: '',
          platform: '',
          pairedAt: DateTime.now(),
        );
  }

  Future<void> unpair(String deviceId) async {
    await _repository.removeDesktop(deviceId);
    await _ticketStore.clear(deviceId);
    // Unpairing is the second event allowed to clear `4003`.
    _connection.clearPairingRevoked();
    if (_lastError == repairMessage) _lastError = null;
    if (_activeDeviceId == deviceId) {
      await _connection.disconnect();
      _releaseFileClient();
      _turn = null;
      _turnInFlight = false;
      _pendingSubmissionId = null;
    }
    await refreshDesktops();
  }

  Future<void> refreshDesktops() async {
    final previousName = _activeDesktopName;
    _desktops = await _repository.listDesktops();
    final currentName = _activeDesktopName;
    if (currentName != previousName &&
        _activeDeviceId != null &&
        remoteActiveFor(state)) {
      // The desktop announced a name after the notification already showed one
      // (or the row changed): refresh the ongoing notification title.
      unawaited(
        MobileBackgroundCoordinator.instance.setRemoteActive(
          true,
          deviceName: currentName,
        ),
      );
    }
    _notify();
  }

  String get _activeDesktopName {
    final deviceId = _activeDeviceId;
    if (deviceId == null) return '';
    for (final desktop in _desktops) {
      if (desktop.deviceId == deviceId) return desktop.displayName;
    }
    return '';
  }

  /// Desktop the remote-notification tap should open.
  ///
  /// Prefers the active desktop; before any connection it falls back to the
  /// first paired computer (newest pairing first, same as the devices list),
  /// or null when nothing is paired.
  Future<PairedDesktop?> activeDesktopForNotification() async {
    final active = _activeDeviceId;
    if (active != null) return _repository.findDesktop(active);
    final list = _desktops.isNotEmpty
        ? _desktops
        : await _repository.listDesktops();
    if (list.isEmpty) return null;
    return _repository.findDesktop(list.first.deviceId);
  }

  /// Devices page: local Drift only, so it works offline.
  Stream<List<PairedDesktop>> watchDesktops() => _repository.watchDesktops();

  /// Refreshes `online` / `name` / `platform` from `GET /relay/devices`.
  ///
  /// Merge rule, in this order:
  /// 1. the local Drift rows stay the authoritative *set* — a snapshot can
  ///    only update rows that are already paired here (a computer this phone
  ///    never paired with would not connect if tapped);
  /// 2. a whole-request failure (`502 presence_unavailable`, timeout, dead
  ///    network) leaves every existing online flag untouched and only marks
  ///    [devicesAvailability] as unavailable — never clears the list.
  Future<void> refreshDevices() async {
    final api = _devicesApi ??= RemoteDevicesApi(
      tokens: _tokenClient,
      store: _ticketStore,
      uuid: _uuid,
      platformToken: _platformToken,
    );
    try {
      // The devices list uses the phone's own ticket; load it from the secure
      // store before `api.list()` reads it synchronously.
      await _ticketStore.warmUp(await _ticketStore.phoneDeviceId());
      final summaries = await api.list();
      for (final summary in summaries) {
        await _repository.applyDeviceSnapshot(
          deviceId: summary.deviceId,
          name: summary.name,
          platform: summary.platform,
          online: summary.online,
        );
      }
      _devicesAvailability = RemoteDevicesAvailability.available;
    } on RemoteDevicesUnavailableException catch (error) {
      _devicesAvailability = RemoteDevicesAvailability.unavailable;
      _log('devices unavailable: ${error.reason}');
    } on RelayHttpException catch (error) {
      _devicesAvailability = RemoteDevicesAvailability.unavailable;
      _log('devices ticket failed: ${error.statusCode} ${error.code}');
    } on Object catch (error) {
      _devicesAvailability = RemoteDevicesAvailability.unavailable;
      _log('devices refresh failed: $error');
    }
    await refreshDesktops();
  }

  // --- connection ----------------------------------------------------------

  /// Dials the paired desktop and resumes an unfinished turn if one is stored.
  Future<void> connect(String deviceId) async {
    if (_connection.isPairingRevoked) {
      // Keep the "pair again" banner: connecting is a no-op on the network
      // until the user re-pairs (see RelayConnection.connect).
      _lastError = repairMessage;
      _log('connect ignored: pairing revoked (4003)');
      _notify();
      return;
    }
    if (_activeDeviceId != deviceId) {
      _messages.clear();
      _turns.clear();
      _turn = null;
      _turnInFlight = false;
      _pendingSubmissionId = null;
      _releaseFileClient();
    }
    _activeDeviceId = deviceId;
    _lastError = null;
    _desktopOnline = false;
    _notify();
    await _connection.connect(deviceId);
  }

  /// Switches to [deviceId], keeping at most one `/ws/phone` socket alive.
  ///
  /// Order is the acceptance criterion: close the old socket with `1000`, wait
  /// for the close to actually finish, and only then dial the new desktop.
  /// Repeated calls for the same target share one in-flight switch, so a page
  /// push racing a tap cannot dial twice.
  ///
  /// The old desktop's turn cursor stays in Drift; switching back resumes it
  /// with `after_seq`.
  Future<void> switchDevice(String deviceId) {
    final pending = _switchInFlight;
    if (pending != null && _switchTarget == deviceId) return pending;
    final future = _performSwitch(deviceId);
    _switchInFlight = future;
    _switchTarget = deviceId;
    return future.whenComplete(() {
      if (identical(_switchInFlight, future)) {
        _switchInFlight = null;
        _switchTarget = null;
      }
    });
  }

  Future<void> _performSwitch(String deviceId) async {
    final current = state;
    if (_activeDeviceId == deviceId) {
      if (_connection.isPairingRevoked) {
        // Re-entering or "retrying" the revoked desktop must keep the
        // "pair again" state instead of clearing the message or dialling.
        _lastError = repairMessage;
        _notify();
        return;
      }
      if (current != RemoteConnState.idle && current != RemoteConnState.failed) {
        // Already dialling or connected to this desktop: nothing to switch.
        return;
      }
    }
    final previous = _activeDeviceId;
    await _connection.disconnect(code: 1000);
    if (previous != null && previous != deviceId) {
      // `4029` is tied to this desktop's phone slots: switching to a different
      // computer must not inherit the block. The same desktop stays blocked
      // until the user taps retry after freeing a slot (`retryAfterBlock`).
      _connection.clearBlock();
      // `pairing_revoked` belongs to the previous desktop's pair too: another
      // computer's pairing is still valid and must be connectable.
      _connection.clearPairingRevoked();
    }
    _releaseFileClient();
    // Only the in-memory turn is dropped; the persisted cursor is what lets
    // the next dial resume from `after_seq`.
    _turn = null;
    _turnInFlight = false;
    _pendingSubmissionId = null;
    _messages.clear();
    _turns.clear();
    _lastError = null;
    _desktopOnline = false;
    _activeDeviceId = deviceId;
    _notify();
    await _connection.connect(deviceId);
  }

  Future<void> disconnect() async {
    await _connection.disconnect();
    _releaseFileClient();
  }

  /// Retry after a `4029` (phone slots full) once the user frees a slot.
  Future<void> retryAfterBlock() async {
    final deviceId = _activeDeviceId;
    _connection.clearBlock();
    if (deviceId != null) await _connection.connect(deviceId);
  }

  // --- conversation --------------------------------------------------------

  /// Sends one message as a new turn.
  ///
  /// No `subscribe_turn` here: the turn does not exist yet, and `turn_id` is
  /// generated by the desktop (`SubscribeTurnCommand.turn_id` is mandatory but
  /// unknowable before the first event).
  Future<void> send(String text) async {
    final content = text.trim();
    if (content.isEmpty) return;
    final deviceId = _activeDeviceId;
    if (deviceId == null) throw StateError('remote_no_active_desktop');
    if (state != RemoteConnState.ready) {
      throw StateError('remote_not_ready');
    }
    final submissionId = _uuid.v4();
    final turn = _turnClient();
    final frame = turn.buildStartTurnFrame(
      content: content,
      clientSubmissionId: submissionId,
      sessionId: turn.sessionId,
    );
    // Enqueue before sending: if the process dies right after the frame left,
    // the next `ready` replays the exact same bytes with the same
    // `client_submission_id` and the desktop deduplicates on it.
    await _repository.enqueueCommand(
      commandId: submissionId,
      deviceId: deviceId,
      frameJson: frame,
    );
    _pendingSubmissionId = submissionId;
    _messages.add(
      RemoteChatMessage(id: 'u:$submissionId', fromUser: true, text: content),
    );
    turn.sendPreparedStart(
      frame: frame,
      submissionId: submissionId,
      sessionId: turn.sessionId,
    );
    _turnInFlight = true;
    _notify();
  }

  /// Cancels the running turn. Queued in the outbox first so an offline tap is
  /// not lost, and re-sent with the same `command_id` on the next `ready`.
  Future<void> cancel() async {
    final deviceId = _activeDeviceId;
    final turn = _turn;
    final turnId = turn?.turnId;
    if (deviceId == null || turn == null || turnId == null) return;

    final commandId = _uuid.v4();
    final frame = turn.buildCancelTurnFrame(
      turnId: turnId,
      commandId: commandId,
    );
    await _repository.enqueueCommand(
      commandId: commandId,
      deviceId: deviceId,
      frameJson: frame,
    );
    if (state == RemoteConnState.ready) turn.send(frame);
    _notify();
  }

  // --- internals -----------------------------------------------------------

  RemoteTurnClient _turnClient() {
    return _turn ??= RemoteTurnClient(
      send: _sendRaw,
      onCursorChanged: (turnId, sessionId, lastSeq) {
        final deviceId = _activeDeviceId;
        if (deviceId == null) return;
        unawaited(
          _repository.saveCursor(
            turnId: turnId,
            deviceId: deviceId,
            lastSeq: lastSeq,
            sessionId: sessionId,
          ),
        );
      },
    );
  }

  Future<RelayTarget> _resolveTarget(String deviceId) async {
    await _ticketStore.warmUp(deviceId);
    final cached = _ticketStore.load(deviceId);
    final phoneId = await _ticketStore.phoneDeviceId();
    final RelayTicket ticket;
    try {
      ticket = await _tokenClient.ensureFresh(
        deviceId: deviceId,
        cached: cached,
        phoneId: phoneId,
        platformToken: _platformToken,
      );
    } on RelayHttpException catch (error) {
      _lastError = _ticketErrorMessage(error);
      // A wiped Keystore / reinstalled app has no ticket and a new phone id,
      // so the relay rejects the exchange with 401/403 while Drift still
      // holds the paired desktop. That is a revoked pairing, not a transient
      // failure: stop retrying and let the UI offer "pair again".
      if (error.isCredentialRejection &&
          error.code != 'platform_token_unavailable' &&
          await _repository.findDesktop(deviceId) != null) {
        _connection.markPairingRevoked();
        _lastError = repairMessage;
      }
      _notify();
      rethrow;
    }
    if (cached == null || cached.accessToken != ticket.accessToken) {
      await _ticketStore.save(ticket);
    }
    return RelayTarget(
      socketUri: RelayEndpoints.phoneSocketUri(_tokenClient.baseUri, deviceId),
      accessToken: ticket.accessToken,
    );
  }

  static String _ticketErrorMessage(RelayHttpException error) {
    if (error.statusCode == 0) return '换票失败，请检查网络后重试。';
    return '换票失败，请稍后重试（HTTP ${error.statusCode}）';
  }

  void _sendRaw(String frame) {
    // The connection enforces the `ready` rule and logs whatever it drops.
    _connection.send(frame);
  }

  void _onStateChanged(RemoteConnState next) {
    if (next == RemoteConnState.blocked) {
      _lastError = '这台电脑的手机位已满（最多 4 台），请先在电脑上退出其他手机。';
    } else if (next == RemoteConnState.idle && _connection.isPairingRevoked) {
      _lastError = repairMessage;
    } else if (next == RemoteConnState.ready) {
      _lastError = null;
      // `ready` means `relay.hello` arrived: the relay has registered this
      // socket and is about to send the initial `relay.presence` for the
      // desktop. Treat the desktop as online until a *newer* presence says
      // otherwise — notifying `ready` with the `false` reset by `connect()`
      // made the header flash (and sometimes stick on) "电脑离线".
      _desktopOnline = true;
    }
    unawaited(
      MobileBackgroundCoordinator.instance.setRemoteActive(
        remoteActiveFor(next),
        deviceName: _activeDesktopName,
      ),
    );
    _notify();
  }

  Future<void> _onReady() async {
    final deviceId = _activeDeviceId;
    if (deviceId == null) return;
    _desktopOnline = true;
    // Tell the UI now instead of after the two Drift round-trips below: the
    // header must not stay on "电脑离线" while the outbox/cursor load.
    _notify();

    // 1. Unacked commands first: a cancel issued while offline must land before
    //    anything else, and it keeps its original command_id. A queued
    //    `start_turn` is replayed byte-for-byte with the same
    //    `client_submission_id`, so the desktop executes it at most once.
    try {
      for (final command in await _repository.pendingCommands(deviceId)) {
        _sendRaw(command.frameJson);
        if (_pendingSubmissionId == null) {
          final restored = _startSubmissionIdOf(command.frameJson);
          if (restored != null) _pendingSubmissionId = restored;
        }
      }
    } on Object catch (error) {
      _log('outbox flush failed: $error');
    }

    // 2. Resume an unfinished turn. `after_seq` is exclusive, so the stored max
    //    seq is exactly what goes on the wire.
    try {
      final cursor = await _repository.loadLatestCursor(deviceId);
      if (cursor != null && cursor.turnId.isNotEmpty) {
        final turn = _turnClient();
        turn.resume(
          turnId: cursor.turnId,
          afterSeq: cursor.lastSeq,
          sessionId: cursor.sessionId,
        );
        _log('resuming ${cursor.turnId} after_seq=${cursor.lastSeq}');
        // A cursor with `lastSeq == 0` means the desktop created the turn but
        // nothing arrived yet; the outbox restore above already recovered the
        // matching `client_submission_id` when the start frame is pending.
      }
    } on Object catch (error) {
      _log('resume failed: $error');
    }
    _notify();
  }

  /// `client_submission_id` of a queued `start_turn` frame, or null.
  static String? _startSubmissionIdOf(String frameJson) {
    try {
      final decoded = jsonDecode(frameJson);
      if (decoded is Map<String, Object?> &&
          decoded['type'] == RelayFrameTypes.startTurn) {
        final id = decoded['client_submission_id'];
        if (id is String && id.isNotEmpty) return id;
      }
    } on FormatException {
      // Not JSON: nothing to recover.
    }
    return null;
  }

  void _onBusinessFrame(String raw) {
    final turn = _turn ?? _turnClient();
    // Read the cursor *before* the frame is handled: `handleFrame` advances it,
    // and an event at or below what has already been rendered is a replay (the
    // desktop re-sending, or a resume that asked for one seq too few). Rendering
    // it again is exactly the duplicated word the acceptance test looks for.
    final rendered = turn.lastSeq;
    final frame = turn.handleFrame(raw);
    switch (frame) {
      case RemoteStreamEventFrame(:final event):
        final isReplay = event.seq != 0 && event.seq <= rendered;
        // The first real event proves the desktop accepted the start_turn:
        // the outbox row is no longer needed for replay.
        if (event.turnId.isNotEmpty || event.seq >= 1) {
          _clearPendingSubmission();
        }
        if (event.isDone) {
          // `done` is terminal and idempotent: even a replayed one only
          // re-confirms the state the bubble is already in.
          _finishTurn(event);
        } else if (!isReplay) {
          _applyStreamEvent(event);
        }
      case RemoteCommandAckFrame(:final commandId, :final accepted):
        if (accepted) {
          unawaited(_repository.deleteCommand(commandId));
        } else {
          unawaited(_repository.markCommandAcked(commandId));
        }
      case RemoteProtocolErrorFrame(:final message, :final errorCode):
        _lastError = message.isEmpty ? errorCode : message;
        // A rejected start_turn (invalid frame, unsupported capability, …) is
        // not worth replaying; a transient error (coordination_unavailable)
        // keeps the row so the next `ready` retries the same submission id.
        if (!_transientProtocolErrors.contains(errorCode)) {
          _clearPendingSubmission();
        }
        _messages.add(
          RemoteChatMessage(
            id: 'e:${_messages.length}',
            fromUser: false,
            text: _lastError!,
            isError: true,
          ),
        );
      case RemoteActiveTurnInfoFrame():
      case RemotePongFrame():
      case RemoteUnknownInboundFrame():
      case null:
        break;
    }
    _notify();
  }

  /// Routes one non-`done` `stream_event` into the turn's structured bubble.
  ///
  /// Only `content` grows the answer text. Everything else is kept apart:
  /// `thinking` and `progress` go to the foldable process, `tool_call` /
  /// `tool_result` pair up into tool rows (and the result's `workspace_items`
  /// / `artifacts` become downloadable attachments), `error` decides between
  /// "cancelled" and "failed". `session`, `session_meta`, `stage_start`,
  /// `stage_end`, `sources` and `result` never touch the bubble: `result`
  /// repeats the whole answer and would double it.
  void _applyStreamEvent(RemoteStreamEvent event) {
    switch (event.type) {
      case 'content':
        if (event.content.isEmpty) return;
        final turn = _turnState(event.turnId);
        turn.text.write(event.content);
        turn.phase = RemoteTurnPhase.writing;
        _renderTurn(turn);
      case 'thinking':
        if (event.content.isEmpty) return;
        final turn = _turnState(event.turnId);
        turn.thinking.write(event.content);
        turn.phase = RemoteTurnPhase.thinking;
        _renderTurn(turn);
      case 'progress':
        final line = event.content.trim();
        if (line.isEmpty) return;
        final turn = _turnState(event.turnId);
        // Deduplicate on content: the desktop sends e.g. `Query: …` twice in
        // a row, and identical stage lines would just be noise in the fold.
        if (_isLowLevelProgress(line)) {
          turn.phase = _progressPhase(event, line);
          return;
        }
        if (turn.progressSeen.add(line)) turn.progress.add(line);
        turn.phase = _progressPhase(event, line);
        _renderTurn(turn);
      case 'tool_call':
        final name = event.content.trim().isNotEmpty
            ? event.content.trim()
            : (_eventString(event, 'tool_name') ?? '');
        if (name.isEmpty) return;
        final turn = _turnState(event.turnId);
        final id = _eventString(event, 'call_id') ??
            _eventString(event, 'tool_call_id') ??
            '$name#${turn.tools.length}';
        turn.tools.add(
          RemoteToolCall(
            id: id,
            name: name,
            summary: remoteToolSummary(event.metadata),
          ),
        );
        turn.phase = RemoteTurnPhase.tool;
        _renderTurn(turn);
      case 'tool_result':
        final attachments = remoteAttachmentsFromToolResult(event.metadata);
        final callId = _eventString(event, 'call_id');
        final toolCallId = _eventString(event, 'tool_call_id');
        final resultName =
            _eventString(event, 'tool_name') ?? _eventString(event, 'tool');
        final known = _turns[event.turnId];
        var index = -1;
        if (known != null) {
          if (callId != null) {
            index = known.tools.indexWhere((tool) => tool.id == callId);
          }
          if (index < 0 && toolCallId != null) {
            index = known.tools.indexWhere((tool) => tool.id == toolCallId);
          }
          if (index < 0 && resultName != null) {
            index = known.tools.lastIndexWhere(
              (tool) => !tool.done && tool.name == resultName,
            );
          }
          if (index < 0) {
            index = known.tools.lastIndexWhere((tool) => !tool.done);
          }
        }
        // An orphan `tool_result` — no matching call, no tool name to fall
        // back to, and no generated file — carries nothing for the bubble:
        // skip it instead of materialising or re-rendering an empty one.
        if (index < 0 && resultName == null && attachments.isEmpty) return;
        final turn = known ?? _turnState(event.turnId);
        if (attachments.isNotEmpty) {
          turn.attachments = mergeRemoteAttachments(
            turn.attachments,
            attachments,
          );
        }
        final resultSummary = shortenRemoteText(event.content.split('\n').first);
        if (index >= 0) {
          turn.tools[index] = turn.tools[index].copyWith(
            done: true,
            resultSummary: resultSummary,
          );
        } else if (resultName != null) {
          // Resumed mid-turn: the call frame is behind us, still show the row.
          turn.tools.add(
            RemoteToolCall(
              id: callId ?? toolCallId ?? '$resultName#${turn.tools.length}',
              name: resultName,
              summary: '',
              done: true,
              resultSummary: resultSummary,
            ),
          );
        }
        turn.phase = RemoteTurnPhase.tool;
        _renderTurn(turn);
      case 'error':
        final turn = _turnState(event.turnId);
        final status = _eventString(event, 'status') ?? '';
        final content = event.content.trim();
        if (status == 'cancelled' || content == 'Turn cancelled') {
          turn.status = RemoteTurnStatus.cancelled;
          turn.errorText = '';
        } else {
          turn.status = RemoteTurnStatus.failed;
          final code = _eventString(event, 'error_code') ?? '';
          turn.errorText = content.isNotEmpty
              ? content
              : (code.isNotEmpty ? code : '');
        }
        // A terminal error stops the spinner even before `done` lands.
        _renderTurn(turn, streaming: false);
      default:
        // session / session_meta / stage_start / stage_end / sources / result
        // and any unknown future event: metadata only, never bubble content.
        break;
    }
  }

  /// Background plumbing lines (`HTTP Request: POST https://…`) that would
  /// only add noise to the folded process list.
  static bool _isLowLevelProgress(String line) {
    final lower = line.toLowerCase();
    return lower.startsWith('http request:') ||
        lower.startsWith('http response:');
  }

  static RemoteTurnPhase _progressPhase(RemoteStreamEvent event, String line) {
    final callKind = _eventString(event, 'call_kind')?.toLowerCase() ?? '';
    final lower = line.toLowerCase();
    if (callKind.contains('tool')) return RemoteTurnPhase.tool;
    if (callKind.contains('rag') ||
        callKind.contains('retriev') ||
        callKind.contains('search') ||
        lower.startsWith('query:') ||
        lower.contains('retriev') ||
        lower.contains('knowledge base') ||
        lower.contains('searching kb')) {
      return RemoteTurnPhase.retrieving;
    }
    return RemoteTurnPhase.thinking;
  }

  static String? _eventString(RemoteStreamEvent event, String key) {
    final value = event.metadata[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
    return null;
  }

  _TurnAccumulator _turnState(String turnId) =>
      _turns.putIfAbsent(turnId, () => _TurnAccumulator(turnId));

  /// Publishes [turn]'s current buffers as the immutable bubble `a:<turnId>`.
  void _renderTurn(_TurnAccumulator turn, {bool streaming = true}) {
    final id = 'a:${turn.turnId}';
    final message = RemoteChatMessage(
      id: id,
      fromUser: false,
      text: turn.text.toString(),
      thinking: turn.thinking.toString(),
      progress: List<String>.unmodifiable(turn.progress),
      tools: List<RemoteToolCall>.unmodifiable(turn.tools),
      attachments: List<RemoteChatAttachment>.unmodifiable(turn.attachments),
      // Only a turn that is still running may render as streaming: once an
      // `error` frame has settled it to cancelled/failed, a late `progress`
      // or `content` must not revive the spinner or change the status.
      streaming: streaming && turn.status == RemoteTurnStatus.streaming,
      status: streaming && turn.status == RemoteTurnStatus.streaming
          ? RemoteTurnStatus.streaming
          : turn.status,
      errorText: turn.errorText,
      phase: turn.phase,
    );
    final index = _messages.indexWhere((existing) => existing.id == id);
    if (index < 0) {
      _messages.add(message);
    } else {
      _messages[index] = message;
    }
  }

  void _clearPendingSubmission() {
    final pending = _pendingSubmissionId;
    if (pending == null) return;
    _pendingSubmissionId = null;
    unawaited(_repository.deleteCommand(pending));
  }

  /// Settles the turn on the `done` frame.
  ///
  /// `metadata.status` decides the terminal state: `cancelled` / `failed` are
  /// kept as such, anything else (including a missing field) means completed.
  /// A turn that already recorded a failure or a cancel on its `error` frame
  /// keeps that state if `done` is vaguer than it was.
  void _finishTurn(RemoteStreamEvent event) {
    final turnId = event.turnId;
    final doneStatus = _eventString(event, 'status') ?? '';
    final reported = switch (doneStatus) {
      'cancelled' => RemoteTurnStatus.cancelled,
      'failed' => RemoteTurnStatus.failed,
      _ => RemoteTurnStatus.completed,
    };
    if (turnId.isNotEmpty) {
      final existing = _turns[turnId];
      if (existing != null) {
        if (reported != RemoteTurnStatus.completed) {
          existing.status = reported;
        } else if (existing.status != RemoteTurnStatus.failed &&
            existing.status != RemoteTurnStatus.cancelled) {
          existing.status = RemoteTurnStatus.completed;
        }
        if (existing.status == RemoteTurnStatus.failed &&
            existing.errorText.isEmpty) {
          final code = _eventString(event, 'error_code') ?? '';
          existing.errorText = code;
        }
        _renderTurn(existing, streaming: false);
      } else if (reported != RemoteTurnStatus.completed) {
        // The turn ended before producing any bubble (e.g. cancelled while
        // still queued): still show why, instead of nothing at all.
        final turn = _turnState(turnId);
        turn.status = reported;
        if (reported == RemoteTurnStatus.failed) {
          turn.errorText = _eventString(event, 'error_code') ?? '';
        }
        _renderTurn(turn, streaming: false);
      }
      unawaited(_repository.deleteCursor(turnId));
    }
    // Fallback cleanup: normally the first StreamEvent already removed it.
    _clearPendingSubmission();
    _turnInFlight = false;
    _turn?.endTurn();
  }

  void _onControlFrame(RelayControlFrame frame) {
    if (frame is RelayErrorFrame) {
      if (frame.code == 'pairing_revoked') {
        // Terminal, never a generic "中继提示：pairing_revoked": the pair is
        // gone, so settle on revoked + idle with the repair message. Calling
        // the connection again is idempotent and keeps both layers in step.
        _connection.markPairingRevoked();
        _lastError = repairMessage;
      } else {
        _lastError = '中继提示：${frame.code}';
      }
    }
    _notify();
  }

  void _onPresence(RelayPresenceFrame frame) {
    _desktopOnline = frame.online;
    final deviceId = _activeDeviceId;
    if (deviceId != null) {
      unawaited(_writePresence(deviceId, frame));
    }
    // `online:false` greys the row but deliberately does NOT close the socket:
    // staying connected through a presence blip is the M5 tolerance policy,
    // not M2's job.
    _notify();
  }

  /// Persists `relay.presence` into the paired-desktop row.
  ///
  /// `ts` is epoch **seconds** and is the only source for `lastSeenAt` — the
  /// moment the frame arrived on this phone is not when the desktop was last
  /// seen. `online:false` frames carry no usable timestamp, so they only flip
  /// the flag and leave `lastSeenAt` as the last time it was really seen.
  Future<void> _writePresence(String deviceId, RelayPresenceFrame frame) async {
    final seenAt = frame.online && frame.ts > 0
        ? DateTime.fromMillisecondsSinceEpoch(frame.ts * 1000, isUtc: true)
        : null;
    try {
      await _repository.updatePresence(
        deviceId: deviceId,
        online: frame.online,
        lastSeenAt: seenAt,
      );
    } on Object catch (error) {
      _log('presence write failed: $error');
    }
  }

  // --- file browsing -------------------------------------------------------

  /// Called when the files page opens.
  ///
  /// Refreshes the *desktop* ticket once up front so the first listing does
  /// not also pay for a ticket exchange, then hands out the client the page
  /// keeps until [leaveFileBrowsing]. File logic itself stays out of
  /// [RemoteTurnClient]: this is lifecycle and nothing else.
  Future<RemoteFileTunnelClient?> enterFileBrowsing({String? deviceId}) async {
    final client = await createFileClient(deviceId: deviceId);
    if (client == null) return null;
    _releaseFileClient();
    _fileClient = client;
    _notify();
    return client;
  }

  /// Builds a ready-to-use tunnel client for [deviceId] (default: the active
  /// desktop) after refreshing its phone ticket.
  ///
  /// Unlike [enterFileBrowsing] this does not take ownership of [_fileClient]:
  /// the chat page's attachment downloads get their own short-lived client, so
  /// they can neither cancel nor be cancelled by the files page's
  /// open/leave lifecycle. The caller disposes it when the download ends.
  Future<RemoteFileTunnelClient?> createFileClient({String? deviceId}) async {
    final target = deviceId ?? _activeDeviceId;
    if (target == null) return null;
    final phoneId = await _ticketStore.phoneDeviceId();
    await _ticketStore.warmUp(target);
    final cached = _ticketStore.load(target);
    final ticket = await _tokenClient.ensureFresh(
      deviceId: target,
      cached: cached,
      role: 'phone',
      phoneId: phoneId,
      platformToken: _platformToken,
    );
    if (cached == null || cached.accessToken != ticket.accessToken) {
      await _ticketStore.save(ticket);
    }
    if (_disposed) return null;
    return RemoteFileTunnelClient(
      tokens: _tokenClient,
      store: _ticketStore,
      deviceId: target,
      platformToken: _platformToken,
    );
  }

  /// Called when the files page closes: cancels in-flight requests.
  Future<void> leaveFileBrowsing() async {
    final client = _fileClient;
    _fileClient = null;
    _notify();
    await client?.dispose();
  }

  void _releaseFileClient() {
    final client = _fileClient;
    if (client == null) return;
    _fileClient = null;
    unawaited(client.dispose());
  }

  RelayPairingException _asPairingException(
    RelayHttpException error, {
    required String stage,
  }) {
    // 401/403 on /relay/token is the one premise M1 could not verify from the
    // client: it means the relay does not accept this account's token, which is
    // a server-side decision, not something the app may work around.
    final hint = error.isCredentialRejection
        ? '（中继未接受账号 token，${error.code}）'
        : '';
    return RelayPairingException('$stage失败：${error.code}$hint');
  }

  void _log(String message) {
    if (kDebugMode) debugPrint('[remote] $message');
    // Release APKs cannot be observed from adb: mirror the connection layer's
    // state transitions (close code/action, retry delay, presence) into the
    // in-app Flutter log so "settings → Flutter log" shows what happened.
    // FlutterLogger is a no-op unless the user enabled logging and redacts
    // sensitive text before writing.
    FlutterLogger.log(message, tag: 'ThinkBuddyRemote');
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(MobileBackgroundCoordinator.instance.setRemoteActive(false));
    _releaseFileClient();
    _devicesApi?.close();
    unawaited(_stateSub.cancel());
    unawaited(_helloSub.cancel());
    unawaited(_businessSub.cancel());
    unawaited(_controlSub.cancel());
    unawaited(_presenceSub.cancel());
    _connection.dispose();
    super.dispose();
  }
}

/// Mutable scratch state for one assistant turn while its events stream in.
///
/// String deltas are appended to [StringBuffer]s (O(1) amortised) and only
/// snapshotted into an immutable [RemoteChatMessage] when the bubble is
/// rendered — a single turn can carry several thousand `thinking` chunks.
class _TurnAccumulator {
  _TurnAccumulator(this.turnId);

  final String turnId;
  final StringBuffer text = StringBuffer();
  final StringBuffer thinking = StringBuffer();
  final List<String> progress = <String>[];
  final Set<String> progressSeen = <String>{};
  final List<RemoteToolCall> tools = <RemoteToolCall>[];
  List<RemoteChatAttachment> attachments = <RemoteChatAttachment>[];
  RemoteTurnStatus status = RemoteTurnStatus.streaming;
  RemoteTurnPhase phase = RemoteTurnPhase.thinking;
  String errorText = '';
}

/// Pairing failure with a message that is safe to show to a user.
class RelayPairingException implements Exception {
  const RelayPairingException(this.message);

  final String message;

  @override
  String toString() => message;
}
