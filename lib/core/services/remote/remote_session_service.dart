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
    RemoteDevicesApi? devicesApi,
  }) : _repository = repository,
       _ticketStore = ticketStore,
       _tokenClient = tokenClient,
       _platformToken = platformToken,
       _uuid = uuid ?? const Uuid(),
       _devicesApi = devicesApi {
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

  /// Latest `GET /relay/devices` snapshot (memory only; zero Drift migration).
  List<RemoteDeviceSummary> _discovered = const <RemoteDeviceSummary>[];

  // --- multi-phone ownership gate (v2) -------------------------------------
  /// Turns this phone has claimed (own submit / outbox replay / local cursor).
  final Set<String> _claimedTurnIds = <String>{};

  /// Foreign turns already rejected, so a burst of their events is not
  /// re-evaluated every frame.
  final Set<String> _rejectedTurnIds = <String>{};

  /// null = no first frame seen yet; true = an old desktop that does not echo
  /// `client_submission_id`, so every event is rendered (v1 behaviour).
  bool? _legacyBroadcast;

  /// `session_id` restored from the local conversation's extras; seeds the
  /// turn client so a second message continues the same desktop session.
  String? _conversationSessionId;

  /// Persistence hooks assigned by `RemoteController` while a locally stored
  /// conversation is bound (v2 §4.2). Plain callbacks keep this core layer
  /// free of any database dependency.
  void Function(String text)? onUserMessage;
  void Function(RemoteChatMessage message, String turnId)? onAssistantMessage;

  /// Fired whenever the turn cursor advances: `(turnId, sessionId, lastSeq)`.
  void Function(String turnId, String? sessionId, int lastSeq)? onTurnCursor;

  /// The one user-facing sentence for `4003`. Kept as a constant so the banner
  /// cannot silently change while the flag is still set.
  static const String repairMessage = '已从这台电脑移除，可重新连接';

  /// The one user-facing sentence for `4004`.
  static const String remoteDisabledMessage = '电脑未开启远程连接';

  /// The one-tap connect was answered by a relay/desktop that does not know
  /// the v2 endpoint yet.
  static const String connectUnsupportedMessage = '电脑端版本过旧，请升级电脑端后重试';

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

  /// True after `4004`: the desktop has 「允许移动设备远程连接」 switched off.
  bool get isRemoteDisabled => _connection.isRemoteDisabled;

  /// True when the session cannot dial without the user acting first (4003 or
  /// 4004). The UI uses it to decide "重试连接" vs a plain retry.
  bool get needsReconnect =>
      _connection.isPairingRevoked || _connection.isRemoteDisabled;

  /// Last `GET /relay/devices` snapshot (all account devices, including ones
  /// not paired on this phone). Empty until the first successful refresh.
  List<RemoteDeviceSummary> get discovered =>
      List<RemoteDeviceSummary>.unmodifiable(_discovered);

  /// Snapshot entry for [deviceId], or null when absent/failed.
  RemoteDeviceSummary? discoveredFor(String deviceId) {
    for (final summary in _discovered) {
      if (summary.deviceId == deviceId) return summary;
    }
    return null;
  }

  /// Whether [deviceId] currently accepts remote connections. Unknown (no
  /// snapshot / old relay without the field) is treated as enabled.
  bool remoteEnabledFor(String deviceId) =>
      discoveredFor(deviceId)?.remoteEnabled ?? true;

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

  // --- connecting ----------------------------------------------------------

  /// v2 免配对码一键连接：`POST /relay/devices/{id}/connect` with this phone's
  /// own ticket, then store the pair locally.
  ///
  /// Steps (order matters):
  /// 1. mint/refresh the phone-scoped ticket (`role=phone, device_id=phoneId`);
  /// 2. call the relay: it checks the account, the desktop's `remote_enabled`
  ///    switch, and upserts the pair (idempotent, also un-revokes);
  /// 3. add the row to the local paired set (name from `device_name`);
  /// 4. clear the 4003/4004 flags so the caller can dial.
  ///
  /// The desktop-scoped ticket for `/ws/phone?d=<desktop>` is NOT minted here:
  /// the existing [_resolveTarget] does that on dial, and the relay accepts it
  /// as long as the pair exists.
  Future<PairedDesktop> connectWithoutCode(
    String deviceId, {
    String phoneLabel = '',
  }) async {
    final id = deviceId.trim();
    if (id.isEmpty) {
      throw const RelayPairingException('设备 ID 不能为空');
    }
    final api = _devicesApi ??= RemoteDevicesApi(
      tokens: _tokenClient,
      store: _ticketStore,
      uuid: _uuid,
      platformToken: _platformToken,
    );
    final phoneId = await _ticketStore.phoneDeviceId();
    await _ticketStore.warmUp(phoneId);
    final ConnectReceipt receipt;
    try {
      receipt = await api.connect(id, phoneLabel: phoneLabel.trim());
    } on RemoteDevicesUnavailableException catch (error) {
      throw RelayPairingException(
        error.reason == 'timeout'
            ? '连接失败：请求超时，请检查网络后重试'
            : '连接失败：网络不可用，请检查网络后重试',
      );
    } on RelayHttpException catch (error) {
      throw RelayPairingException(_connectErrorMessage(error));
    }

    final pairedAt = receipt.pairedAt.millisecondsSinceEpoch == 0
        ? DateTime.now()
        : receipt.pairedAt;
    final summary = discoveredFor(receipt.deviceId);
    await _repository.upsertDesktop(
      deviceId: receipt.deviceId,
      name: receipt.deviceName.isNotEmpty
          ? receipt.deviceName
          : (summary?.name ?? ''),
      platform: summary?.platform ?? '',
      pairedAt: pairedAt,
    );
    // A fresh connect is one of the events allowed to clear both terminal
    // flags (the other is switching to another desktop / unpairing).
    _connection.clearPairingRevoked();
    _connection.clearRemoteDisabled();
    if (_lastError == repairMessage || _lastError == remoteDisabledMessage) {
      _lastError = null;
    }
    await refreshDesktops();
    _log(
      'connected to ${receipt.deviceId} (${receipt.deviceName}), '
      'scopes=${receipt.scopes.join(",")}',
    );
    return (await _repository.findDesktop(receipt.deviceId)) ??
        PairedDesktop(
          deviceId: receipt.deviceId,
          name: receipt.deviceName,
          platform: summary?.platform ?? '',
          pairedAt: pairedAt,
        );
  }

  /// Maps a failed one-tap connect onto a user-facing sentence.
  static String _connectErrorMessage(RelayHttpException error) {
    final code = error.code;
    if (error.statusCode == 404) {
      // `device_not_found` is the relay's deliberate 404 (not in this account
      // or deleted); any other 404 means the relay/PC predates v2.
      return code == 'device_not_found'
          ? '未找到这台电脑，请确认电脑已登录同一账号'
          : connectUnsupportedMessage;
    }
    if (error.statusCode == 405 || error.statusCode == 501) {
      return connectUnsupportedMessage;
    }
    if (error.statusCode == 403 && code == 'remote_disabled') {
      return remoteDisabledMessage;
    }
    if (error.statusCode == 0) return '连接失败：网络不可用，请检查网络后重试';
    return '连接失败：${code.isEmpty ? 'HTTP ${error.statusCode}' : code}';
  }

  Future<void> unpair(String deviceId) async {
    await _repository.removeDesktop(deviceId);
    await _ticketStore.clear(deviceId);
    // Unpairing is the second event allowed to clear `4003` / `4004`.
    _connection.clearPairingRevoked();
    _connection.clearRemoteDisabled();
    if (_lastError == repairMessage || _lastError == remoteDisabledMessage) {
      _lastError = null;
    }
    if (_activeDeviceId == deviceId) {
      await _connection.disconnect();
      _releaseFileClient();
      _turn = null;
      _turnInFlight = false;
      _pendingSubmissionId = null;
      _resetOwnership();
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
  ///    [devicesAvailability] as unavailable — never clears the list;
  /// 3. duplicate identities are folded: `device_id` is generated by the PC
  ///    (``relay.json``); regenerating it leaves a second, same-named row on
  ///    the relay until the PC registers itself again. Two rows sharing a
  ///    non-empty `name` + `platform` are the same computer — only the best
  ///    one (online → the bound desktop → newest `lastSeenAt` / `createdAt`)
  ///    stays in [discovered], and the stale identity's local paired row is
  ///    forgotten (same as a local row the snapshot no longer lists while a
  ///    same-named, same-platform replacement does). A local row absent from
  ///    the snapshot with **no** replacement is kept: the PC may simply be
  ///    offline.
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
      final folded = _foldDeviceSnapshot(summaries);
      _discovered = folded.kept;
      for (final summary in folded.kept) {
        await _repository.applyDeviceSnapshot(
          deviceId: summary.deviceId,
          name: summary.name,
          platform: summary.platform,
          online: summary.online,
        );
      }
      await _dropSupersededDesktops(folded.kept, folded.replacements);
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

  /// Identity key used to recognise the same computer behind two device ids.
  /// Empty name or platform never merges (a blank value matches everything).
  static String? _deviceIdentityKey(String name, String platform) {
    final trimmedName = name.trim();
    final trimmedPlatform = platform.trim();
    if (trimmedName.isEmpty || trimmedPlatform.isEmpty) return null;
    return '$trimmedPlatform\u0000$trimmedName';
  }

  /// Whether [candidate] should represent its identity group instead of
  /// [current]: online first (a live PC row beats a lingering offline one),
  /// then the desktop this phone is currently bound to, then the newest
  /// `lastSeenAt`, then the newest `createdAt`, then the smaller device id so
  /// the choice is stable across refreshes.
  bool _preferDeviceSummary(
    RemoteDeviceSummary candidate,
    RemoteDeviceSummary current,
  ) {
    if (candidate.online != current.online) return candidate.online;
    final candidateActive = candidate.deviceId == _activeDeviceId;
    final currentActive = current.deviceId == _activeDeviceId;
    if (candidateActive != currentActive) return candidateActive;
    final candidateSeen = candidate.lastSeenAt;
    final currentSeen = current.lastSeenAt;
    if (candidateSeen != null || currentSeen != null) {
      if (candidateSeen == null) return false;
      if (currentSeen == null) return true;
      final cmp = candidateSeen.compareTo(currentSeen);
      if (cmp != 0) return cmp > 0;
    }
    final candidateCreated = candidate.createdAt;
    final currentCreated = current.createdAt;
    if (candidateCreated != null || currentCreated != null) {
      if (candidateCreated == null) return false;
      if (currentCreated == null) return true;
      final cmp = candidateCreated.compareTo(currentCreated);
      if (cmp != 0) return cmp > 0;
    }
    return candidate.deviceId.compareTo(current.deviceId) < 0;
  }

  /// Folds a `/relay/devices` snapshot by identity (`name` + `platform`),
  /// keeping the original order of the surviving rows.
  ({
    List<RemoteDeviceSummary> kept,
    Map<String, String> replacements,
  })
  _foldDeviceSnapshot(List<RemoteDeviceSummary> summaries) {
    final winners = <String, RemoteDeviceSummary>{};
    for (final summary in summaries) {
      final key = _deviceIdentityKey(summary.name, summary.platform);
      if (key == null) continue;
      final current = winners[key];
      if (current == null || _preferDeviceSummary(summary, current)) {
        winners[key] = summary;
      }
    }
    final kept = <RemoteDeviceSummary>[];
    final keptIds = <String>{};
    final replacements = <String, String>{};
    for (final summary in summaries) {
      if (!keptIds.add(summary.deviceId)) continue;
      final key = _deviceIdentityKey(summary.name, summary.platform);
      final winner = key == null ? null : winners[key];
      if (winner != null && winner.deviceId != summary.deviceId) {
        replacements[summary.deviceId] = winner.deviceId;
        continue;
      }
      kept.add(summary);
    }
    return (kept: kept, replacements: replacements);
  }

  /// Removes local paired rows that a same-computer replacement has
  /// superseded (folded snapshot duplicates, or local rows missing from the
  /// snapshot that now has a same-identity row). If the removed row was the
  /// bound desktop, the session is torn down like [unpair] does.
  Future<void> _dropSupersededDesktops(
    List<RemoteDeviceSummary> kept,
    Map<String, String> replacements,
  ) async {
    final snapshotIds = <String>{for (final summary in kept) summary.deviceId};
    final byIdentity = <String, String>{};
    for (final summary in kept) {
      final key = _deviceIdentityKey(summary.name, summary.platform);
      if (key != null) byIdentity[key] = summary.deviceId;
    }
    final local = await _repository.listDesktops();
    final localIds = <String>{for (final desktop in local) desktop.deviceId};
    final superseded = <String, String>{...replacements};
    for (final desktop in local) {
      if (snapshotIds.contains(desktop.deviceId)) continue;
      final key = _deviceIdentityKey(desktop.name, desktop.platform);
      final replacement = key == null ? null : byIdentity[key];
      if (replacement != null && replacement != desktop.deviceId) {
        superseded[desktop.deviceId] = replacement;
      }
    }
    for (final entry in superseded.entries) {
      final staleId = entry.key;
      if (!localIds.contains(staleId) && _activeDeviceId != staleId) continue;
      _log('superseded desktop $staleId replaced by ${entry.value}');
      await _repository.removeDesktop(staleId);
      await _ticketStore.clear(staleId);
      if (_activeDeviceId == staleId) {
        await _connection.disconnect();
        _releaseFileClient();
        _turn = null;
        _turnInFlight = false;
        _pendingSubmissionId = null;
        _resetOwnership();
      }
    }
  }

  // --- connection ----------------------------------------------------------

  /// Dials the paired desktop and resumes an unfinished turn if one is stored.
  Future<void> connect(String deviceId) async {
    if (_connection.isPairingRevoked) {
      // Keep the "removed from this computer" banner: connecting is a no-op on
      // the network until the user retries via免码 connect (retryConnection).
      _lastError = repairMessage;
      _log('connect ignored: pairing revoked (4003)');
      _notify();
      return;
    }
    if (_connection.isRemoteDisabled) {
      _lastError = remoteDisabledMessage;
      _log('connect ignored: remote disabled (4004)');
      _notify();
      return;
    }
    if (_activeDeviceId != deviceId) {
      _messages.clear();
      _turns.clear();
      _conversationSessionId = null;
      _turn = null;
      _turnInFlight = false;
      _pendingSubmissionId = null;
      _resetOwnership();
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
        // Re-entering the removed desktop keeps the message instead of
        // clearing it or dialling (retry goes through retryConnection).
        _lastError = repairMessage;
        _notify();
        return;
      }
      if (_connection.isRemoteDisabled) {
        _lastError = remoteDisabledMessage;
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
      // `pairing_revoked` / `remote_disabled` belong to the previous desktop's
      // pair too: another computer's pairing is still valid.
      _connection.clearPairingRevoked();
      _connection.clearRemoteDisabled();
    }
    _releaseFileClient();
    // Only the in-memory turn is dropped; the persisted cursor is what lets
    // the next dial resume from `after_seq`.
    _turn = null;
    _turnInFlight = false;
    _pendingSubmissionId = null;
    _resetOwnership();
    _messages.clear();
    _turns.clear();
    _conversationSessionId = null;
    _lastError = null;
    _desktopOnline = false;
    _activeDeviceId = deviceId;
    _notify();
    await _connection.connect(deviceId);
  }

  /// 「重试连接」 (v2 §6.1).
  ///
  /// For `4004`/`4003` the local flags may be stale: refresh the snapshot
  /// first. Still disabled -> keep the message; enabled -> clear the flag and
  /// dial (a 4003 may need a fresh免码 connect to recreate the pair).
  /// A `4029` block keeps its own retry; everything else redials directly.
  Future<void> retryConnection() async {
    final deviceId = _activeDeviceId;
    if (deviceId == null) return;
    if (_connection.isRemoteDisabled || _connection.isPairingRevoked) {
      await refreshDevices();
      final summary = discoveredFor(deviceId);
      if (summary != null && !summary.remoteEnabled) {
        _lastError = remoteDisabledMessage;
        _notify();
        return;
      }
      if (_connection.isPairingRevoked) {
        // 4003 removed the pair: only a fresh connect can recreate it.
        try {
          await connectWithoutCode(deviceId);
        } on RelayPairingException catch (error) {
          _lastError = error.message;
          _notify();
          return;
        }
      }
      _connection.clearRemoteDisabled();
      _connection.clearPairingRevoked();
      _lastError = null;
      _desktopOnline = false;
      await _connection.connect(deviceId);
      return;
    }
    if (_connection.isBlocked) {
      await retryAfterBlock();
      return;
    }
    _lastError = null;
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
    onUserMessage?.call(content);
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
      sessionId: _conversationSessionId,
      onCursorChanged: (turnId, sessionId, lastSeq) {
        final deviceId = _activeDeviceId;
        if (deviceId == null) return;
        if (sessionId != null && sessionId.isNotEmpty) {
          _conversationSessionId = sessionId;
        }
        onTurnCursor?.call(turnId, sessionId, lastSeq);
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

  /// Replaces the in-memory transcript with messages loaded from a locally
  /// stored conversation (v2 §4.5) and restores its desktop session id.
  ///
  /// Call after the socket target is chosen: switching desktop clears the
  /// transcript, so hydrating before `switchDevice` would be wiped.
  void hydrateTranscript(
    List<RemoteChatMessage> messages, {
    String? sessionId,
  }) {
    _messages
      ..clear()
      ..addAll(messages);
    _turns.clear();
    _pendingSubmissionId = null;
    _turnInFlight = false;
    _resetOwnership();
    _turn = null;
    _conversationSessionId = (sessionId ?? '').isEmpty ? null : sessionId;
    _notify();
  }

  /// The assistant bubble currently streaming, or null when no turn is open.
  ///
  /// Used when leaving a conversation mid-turn so the partial answer can be
  /// persisted once as cancelled.
  RemoteChatMessage? snapshotInFlightAssistant() {
    if (!_turnInFlight) return null;
    final turnId = _turn?.turnId;
    if (turnId == null || turnId.isEmpty) return null;
    final id = 'a:$turnId';
    for (final message in _messages) {
      if (message.id == id) return message;
    }
    return null;
  }

  /// Drops the active callback binding (leaving a stored conversation).
  void clearConversationBinding() {
    onUserMessage = null;
    onAssistantMessage = null;
    onTurnCursor = null;
    _conversationSessionId = null;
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
      } else if (error.code == 'remote_disabled') {
        _connection.markRemoteDisabled();
        _lastError = remoteDisabledMessage;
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
    } else if (next == RemoteConnState.idle && _connection.isRemoteDisabled) {
      _lastError = remoteDisabledMessage;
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
        // The persisted cursor row is this phone's proof of ownership: the
        // resumed turn's frames no longer carry client_submission_id (only
        // seq 1 did), and they must pass the gate without re-claiming.
        _claimedTurnIds.add(cursor.turnId);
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

  /// Multi-phone ownership gate (v2 §3.3).
  ///
  /// The relay broadcasts every desktop frame to every connected phone; the
  /// desktop echoes `metadata.client_submission_id` on the first frame of a
  /// turn so each phone can claim its own `turn_id`. A foreign turn is dropped
  /// before it can touch the cursor, `_turnId` or `session_id`.
  bool _admitEvent(RemoteStreamEvent event) {
    final turnId = event.turnId;
    if (turnId.isEmpty) return true;
    if (_claimedTurnIds.contains(turnId)) return true;
    if (_rejectedTurnIds.contains(turnId)) return false;
    final cid = event.metadata['client_submission_id'];
    if (cid is String && cid.isNotEmpty) {
      _legacyBroadcast = false;
      if (cid == _pendingSubmissionId) {
        _claimedTurnIds.add(turnId);
        _log('claimed turn $turnId for submission $cid');
        return true;
      }
      _rejectedTurnIds.add(turnId);
      _log('dropped event for foreign turn $turnId');
      return false;
    }
    if (event.seq == 1) {
      // First frame without the key: an older desktop (no echo). Degrade to
      // the v1 behaviour — render every frame of the turn.
      _legacyBroadcast = true;
      _claimedTurnIds.add(turnId);
      return true;
    }
    if (_legacyBroadcast == true) return true;
    _rejectedTurnIds.add(turnId);
    return false;
  }

  void _resetOwnership() {
    _claimedTurnIds.clear();
    _rejectedTurnIds.clear();
    _legacyBroadcast = null;
  }

  void _onBusinessFrame(String raw) {
    final parsed = RemoteInboundFrame.tryParse(raw);
    if (parsed == null) return;
    switch (parsed) {
      case RemoteStreamEventFrame(:final event):
        if (!_admitEvent(event)) return;
        final turn = _turn ?? _turnClient();
        // Read the cursor *before* the frame is handled: `handleFrame` advances
        // it, and an event at or below what has already been rendered is a
        // replay (the desktop re-sending, or a resume that asked for one seq
        // too few). Rendering it again is exactly the duplicated word the
        // acceptance test looks for.
        final rendered = turn.lastSeq;
        turn.handleFrame(raw);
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
      case RemoteProtocolErrorFrame(
        :final message,
        :final errorCode,
        :final clientSubmissionId,
      ):
        // Ownership (v2 §3.2): an echo names the submission; an empty echo is
        // an older desktop and only renders while this phone has a pending
        // submission.
        if (clientSubmissionId.isNotEmpty) {
          if (clientSubmissionId != _pendingSubmissionId) {
            _log('dropped protocol_error for foreign submission');
            return;
          }
        } else if (_pendingSubmissionId == null) {
          _log('dropped protocol_error with no pending submission');
          return;
        }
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
    if (turnId.isNotEmpty) {
      final id = 'a:$turnId';
      for (final message in _messages) {
        if (message.id == id) {
          onAssistantMessage?.call(message, turnId);
          break;
        }
      }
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
      } else if (frame.code == 'remote_disabled') {
        _connection.markRemoteDisabled();
        _lastError = remoteDisabledMessage;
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
