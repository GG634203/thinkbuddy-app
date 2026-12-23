import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/models/conversation.dart';
import '../../../core/services/remote/relay_connection.dart';
import '../../../core/services/remote/remote_chat_message.dart';
import '../../../core/services/remote/remote_devices_api.dart';
import '../../../core/services/remote/remote_session_service.dart';
import '../remote_conversation_store.dart';

/// Page-level state for the remote feature.
///
/// Responsibilities the [RemoteSessionService] deliberately does not have:
/// the paired-desktop list (which comes from Drift and must render in airplane
/// mode), the discovery snapshot merge (v2 §5), the busy/error state of a
/// one-tap connect, and the locally stored remote conversations (v2 §4).
///
/// A controller rather than a `StatefulWidget` field so state survives leaving
/// and re-entering a page, and so widget tests can pump it with in-memory
/// stores.
class RemoteController extends ChangeNotifier {
  RemoteController({
    required RemoteSessionService session,
    required RemoteRepository repository,
    RemoteConversationStore? conversations,
  }) : _session = session,
       _repository = repository,
       _conversations = conversations;

  final RemoteSessionService _session;
  final RemoteRepository _repository;
  final RemoteConversationStore? _conversations;

  StreamSubscription<List<PairedDesktop>>? _desktopsSub;
  List<PairedDesktop> _desktops = const <PairedDesktop>[];
  bool _started = false;

  // --- one-tap connect state ------------------------------------------------
  bool _connecting = false;
  String? _connectError;

  // --- send error (kept out of the widget) ---------------------------------
  String? _sendError;

  // --- active remote conversation ------------------------------------------
  String? _activeConversationId;
  String? _boundDeviceId;

  /// Turns already written to the local transcript, keyed `conv|turn`.
  final Set<String> _persistedTurns = <String>{};

  RemoteSessionService get session => _session;

  /// Paired computers, newest pairing first.
  List<PairedDesktop> get desktops =>
      List<PairedDesktop>.unmodifiable(_desktops);

  /// True while `POST /relay/devices/{id}/connect` (and the ticket mint) run.
  bool get connecting => _connecting;

  /// Message safe to show after a failed one-tap connect.
  String? get connectError => _connectError;

  /// Last `start()` send rejection (socket not ready, …).
  String? get sendError => _sendError;

  /// Latest `GET /relay/devices` snapshot (memory only; v2 §5).
  List<RemoteDeviceSummary> get discovered => _session.discovered;

  /// Snapshot entry for [deviceId], or null when absent.
  RemoteDeviceSummary? discoveredFor(String deviceId) =>
      _session.discoveredFor(deviceId);

  /// Whether [deviceId] currently accepts remote connections (unknown = true).
  bool remoteEnabledFor(String deviceId) =>
      _session.remoteEnabledFor(deviceId);

  bool get isRemoteDisabled => _session.isRemoteDisabled;

  bool get needsReconnect => _session.needsReconnect;

  /// Locally paired row for [deviceId], if any.
  PairedDesktop? desktopById(String deviceId) {
    for (final desktop in _desktops) {
      if (desktop.deviceId == deviceId) return desktop;
    }
    return null;
  }

  bool get hasDesktops => _desktops.isNotEmpty;

  /// Whether presence from the last `GET /relay/devices` is trustworthy.
  RemoteDevicesAvailability get devicesAvailability =>
      _session.devicesAvailability;

  /// True while [refreshDevices] is in flight (pull-to-refresh spinner).
  bool get refreshingDevices => _refreshingDevices;
  bool _refreshingDevices = false;

  String? get activeDeviceId => _session.activeDeviceId;

  /// Conversation currently bound to the remote transcript (null before any
  /// remote conversation is opened).
  String? get activeConversationId => _activeConversationId;

  bool isCurrentDesktop(String deviceId) =>
      _session.activeDeviceId == deviceId &&
      _session.state != RemoteConnState.idle;

  /// True when [deviceId] is the active desktop whose pairing was revoked
  /// (`4003`) and must be re-connected without a code.
  bool isRepairing(String deviceId) =>
      _session.needsRepairing && _session.activeDeviceId == deviceId;

  /// True when [deviceId] is the active desktop that switched remote access
  /// off (`4004`).
  bool isRemoteDisabledFor(String deviceId) =>
      _session.isRemoteDisabled && _session.activeDeviceId == deviceId;

  /// Pull-to-refresh: re-reads `GET /relay/devices`; the local Drift list is
  /// never cleared when that fails.
  Future<void> refreshDevices() async {
    if (_refreshingDevices) return;
    _refreshingDevices = true;
    notifyListeners();
    try {
      await _session.refreshDevices();
    } finally {
      _refreshingDevices = false;
      notifyListeners();
    }
  }

  /// Starts the Drift watch and mirrors the session's notifications.
  ///
  /// Idempotent so every page can call it on entry.
  void start() {
    if (_started) return;
    _started = true;
    _desktopsSub = _repository.watchDesktops().listen((desktops) {
      _desktops = desktops;
      notifyListeners();
    });
    _session.addListener(_onSessionChanged);
    _session.onUserMessage = _onUserMessage;
    _session.onAssistantMessage = _onAssistantMessage;
    _session.onTurnCursor = _onTurnCursor;
  }

  void _onSessionChanged() => notifyListeners();

  // --- one-tap connect (v2 §1.4) -------------------------------------------

  /// Calls `POST /relay/devices/{id}/connect` and stores the pair locally.
  ///
  /// Returns the desktop on success and null on failure, with [connectError]
  /// set — the sheet shows the message rather than catching exceptions.
  Future<PairedDesktop?> connectToDevice(
    String deviceId, {
    String phoneLabel = '',
  }) async {
    if (_connecting) return null;
    _connecting = true;
    _connectError = null;
    notifyListeners();
    try {
      final desktop = await _session.connectWithoutCode(
        deviceId,
        phoneLabel: phoneLabel,
      );
      return desktop;
    } on RelayPairingException catch (error) {
      _connectError = error.message;
      return null;
    } on Object catch (error) {
      _connectError = error.toString();
      return null;
    } finally {
      _connecting = false;
      notifyListeners();
    }
  }

  void clearConnectError() {
    if (_connectError == null) return;
    _connectError = null;
    notifyListeners();
  }

  Future<void> unpair(String deviceId) async {
    await _session.unpair(deviceId);
  }

  /// Desktop the notification tap should open (active, else first paired).
  Future<PairedDesktop?> activeDesktopForNotification() =>
      _session.activeDesktopForNotification();

  /// Switches the single `/ws/phone` socket to [desktop] (or dials it if none).
  ///
  /// Legacy device-scoped entry kept for the notification/test path; the
  /// conversation-scoped flow is [switchTo] / [openConversation].
  Future<void> open(PairedDesktop desktop) =>
      _session.switchDevice(desktop.deviceId);

  /// Devices page tap: switch to [deviceId] without blocking on a page push.
  Future<void> switchDevice(String deviceId) => _session.switchDevice(deviceId);

  Future<void> closeSocket() => _session.disconnect();

  // --- remote conversations (v2 §4) ----------------------------------------

  /// Switches to [deviceId] in a brand-new remote conversation.
  ///
  /// Sequence (v2 §4.4): create the conversation row, append the system line
  /// "已切换到电脑 {name}", then close/dial the socket. The previous
  /// conversation is left untouched in local history.
  Future<String?> switchTo(String deviceId) async {
    final desktop = desktopById(deviceId) ??
        await _repository.findDesktop(deviceId);
    String? conversationId;
    final store = _conversations;
    if (store != null) {
      final conversation = await store.createRemoteConversation(
        deviceId: deviceId,
        deviceName: desktop?.displayName ?? '',
        platform: desktop?.platform ?? '',
      );
      conversationId = conversation.id;
      _bindConversation(conversation);
      // A fresh conversation starts empty even when it dials the same desktop
      // that is already connected (switchDevice would keep the old transcript).
      _session.hydrateTranscript(const <RemoteChatMessage>[]);
    }
    await _session.switchDevice(deviceId);
    notifyListeners();
    return conversationId;
  }

  /// Binding metadata of a stored remote conversation (null for local ones).
  Future<RemoteConversationInfo?> conversationInfo(String conversationId) async {
    final store = _conversations;
    if (store == null) return null;
    return store.conversationInfo(conversationId);
  }

  /// Opens a locally stored remote conversation: binds its device, dials it,
  /// and loads the persisted transcript into the session.
  ///
  /// Returns false when the conversation does not exist or is a local one.
  Future<bool> openConversation(String conversationId) async {
    final store = _conversations;
    if (store == null) return false;
    final conversation = await store.getConversation(conversationId);
    if (conversation == null) return false;
    final deviceId = RemoteConversationStore.deviceIdOf(conversation);
    if (deviceId == null) return false;
    _bindConversation(conversation);
    await _session.switchDevice(deviceId);
    final messages = await store.loadTranscript(conversationId);
    final sessionId = conversation.extras[RemoteConversationStore.sessionIdKey];
    _session.hydrateTranscript(
      messages,
      sessionId: sessionId is String ? sessionId : null,
    );
    notifyListeners();
    return true;
  }

  /// Persists a still-streaming answer as cancelled and unbinds the
  /// conversation; called when leaving the chat page.
  /// [conversationId] guards against a page that was already replaced by a
  /// device switch tearing down the new conversation's socket when it
  /// disposes: only the currently bound conversation may leave.
  Future<void> leaveConversation({String? conversationId}) async {
    if (conversationId != null &&
        _activeConversationId != null &&
        _activeConversationId != conversationId) {
      return;
    }
    final store = _conversations;
    final activeId = _activeConversationId;
    final deviceId = _boundDeviceId;
    if (store != null && activeId != null && deviceId != null) {
      final snapshot = _session.snapshotInFlightAssistant();
      if (snapshot != null) {
        final turnId = snapshot.id.startsWith('a:')
            ? snapshot.id.substring(2)
            : '';
        final key = '$activeId|$turnId';
        if (turnId.isNotEmpty && _persistedTurns.add(key)) {
          try {
            await store.appendAssistantMessage(
              conversationId: activeId,
              message: snapshot.copyWith(
                streaming: false,
                status: RemoteTurnStatus.cancelled,
              ),
              turnId: turnId,
              deviceId: deviceId,
            );
            await store.clearTurn(activeId);
          } on Object catch (error) {
            debugPrint('[remote] persist partial turn failed: $error');
          }
        }
      }
    }
    _activeConversationId = null;
    _boundDeviceId = null;
    _session.clearConversationBinding();
    await closeSocket();
  }

  void _bindConversation(Conversation conversation) {
    _activeConversationId = conversation.id;
    _boundDeviceId = RemoteConversationStore.deviceIdOf(conversation);
    _session.onUserMessage = _onUserMessage;
    _session.onAssistantMessage = _onAssistantMessage;
    _session.onTurnCursor = _onTurnCursor;
  }

  void _onUserMessage(String text) {
    final store = _conversations;
    final conversationId = _activeConversationId;
    if (store == null || conversationId == null) return;
    unawaited(
      store.appendUserMessage(conversationId, text).catchError((Object error) {
        debugPrint('[remote] persist user message failed: $error');
      }),
    );
  }

  void _onAssistantMessage(RemoteChatMessage message, String turnId) {
    final store = _conversations;
    final conversationId = _activeConversationId;
    final deviceId = _boundDeviceId;
    if (store == null ||
        conversationId == null ||
        deviceId == null ||
        turnId.isEmpty) {
      return;
    }
    final key = '$conversationId|$turnId';
    if (!_persistedTurns.add(key)) return;
    unawaited(
      store
          .appendAssistantMessage(
            conversationId: conversationId,
            message: message,
            turnId: turnId,
            deviceId: deviceId,
          )
          .then((_) => store.clearTurn(conversationId))
          .catchError((Object error) {
            debugPrint('[remote] persist assistant message failed: $error');
          }),
    );
  }

  void _onTurnCursor(String turnId, String? sessionId, int lastSeq) {
    final store = _conversations;
    final conversationId = _activeConversationId;
    if (store == null || conversationId == null) return;
    unawaited(
      store
          .updateCursor(conversationId, sessionId: sessionId, turnId: turnId)
          .catchError((Object error) {
            debugPrint('[remote] persist cursor failed: $error');
          }),
    );
  }

  /// 「重试连接」 — a `4003`/`4004` needs a snapshot refresh and possibly a
  /// fresh one-tap connect; everything else redials directly.
  Future<void> retry() async {
    await _session.retryConnection();
  }

  /// Sends one message as a new turn. Returns false when the socket is not
  /// ready, so the composer keeps the text instead of losing it.
  Future<bool> send(String text) async {
    if (text.trim().isEmpty) return false;
    try {
      await _session.send(text);
      _sendError = null;
      return true;
    } on StateError catch (error) {
      _sendError = error.message;
      notifyListeners();
      return false;
    }
  }

  Future<void> cancelTurn() => _session.cancel();

  @override
  void dispose() {
    _session.removeListener(_onSessionChanged);
    if (_session.onUserMessage == _onUserMessage) {
      _session.onUserMessage = null;
      _session.onAssistantMessage = null;
      _session.onTurnCursor = null;
    }
    unawaited(_desktopsSub?.cancel() ?? Future<void>.value());
    super.dispose();
  }
}
