import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/database/remote_repository.dart';
import '../../../core/services/remote/remote_session_service.dart';

/// Page-level state for the remote feature.
///
/// Two responsibilities the [RemoteSessionService] deliberately does not have:
/// the paired-desktop list (which comes from Drift and must render in airplane
/// mode) and the busy/error state of a *pairing attempt* (which has no socket
/// until it succeeds).
///
/// A controller rather than a `StatefulWidget` field so the devices list
/// survives leaving and re-entering the page, and so a widget test can pump it
/// with an in-memory repository.
class RemoteController extends ChangeNotifier {
  RemoteController({
    required RemoteSessionService session,
    required RemoteRepository repository,
  }) : _session = session,
       _repository = repository;

  final RemoteSessionService _session;
  final RemoteRepository _repository;

  StreamSubscription<List<PairedDesktop>>? _desktopsSub;
  List<PairedDesktop> _desktops = const <PairedDesktop>[];
  bool _pairing = false;
  String? _pairingError;
  bool _started = false;

  RemoteSessionService get session => _session;

  /// Paired computers, newest pairing first.
  List<PairedDesktop> get desktops =>
      List<PairedDesktop>.unmodifiable(_desktops);

  /// True while `POST /relay/pairing/verify` (and the two ticket mints) run.
  bool get pairing => _pairing;

  /// Message safe to show under the pairing form.
  String? get pairingError => _pairingError;

  bool get hasDesktops => _desktops.isNotEmpty;

  /// Starts the Drift watch and mirrors the session's notifications.
  ///
  /// Idempotent: the devices page calls it on every build so a hot reload or a
  /// re-entered page cannot double-subscribe.
  void start() {
    if (_started) return;
    _started = true;
    _desktopsSub = _repository.watchDesktops().listen((desktops) {
      _desktops = desktops;
      notifyListeners();
    });
    _session.addListener(_onSessionChanged);
  }

  void _onSessionChanged() => notifyListeners();

  /// Verifies [code] and stores the resulting pair.
  ///
  /// Returns the desktop on success and null on failure, with [pairingError]
  /// set — the page shows the message rather than catching exceptions.
  Future<PairedDesktop?> pair({
    required String code,
    required String phoneLabel,
  }) async {
    if (_pairing) return null;
    _pairing = true;
    _pairingError = null;
    notifyListeners();
    try {
      final desktop = await _session.pair(
        code: code,
        phoneLabel: phoneLabel.trim().isEmpty ? 'phone' : phoneLabel.trim(),
      );
      return desktop;
    } on RelayPairingException catch (error) {
      _pairingError = error.message;
      return null;
    } on Object catch (error) {
      // Anything unexpected (a socket-less HTTP failure, a Drift conflict) must
      // still land on the form instead of an unhandled exception.
      _pairingError = error.toString();
      return null;
    } finally {
      _pairing = false;
      notifyListeners();
    }
  }

  Future<void> unpair(String deviceId) async {
    await _session.unpair(deviceId);
  }

  /// Opens (or reuses) the connection to [desktop].
  Future<void> open(PairedDesktop desktop) =>
      _session.connect(desktop.deviceId);

  Future<void> closeSocket() => _session.disconnect();

  Future<void> retry() async {
    if (_session.isBlocked) {
      await _session.retryAfterBlock();
      return;
    }
    final deviceId = _session.activeDeviceId;
    if (deviceId != null) await _session.connect(deviceId);
  }

  /// Sends one message as a new turn. Returns false when the socket is not
  /// ready, so the composer keeps the text instead of losing it.
  Future<bool> send(String text) async {
    if (text.trim().isEmpty) return false;
    try {
      await _session.send(text);
      return true;
    } on StateError catch (error) {
      _pairingError = error.message;
      notifyListeners();
      return false;
    }
  }

  Future<void> cancelTurn() => _session.cancel();

  @override
  void dispose() {
    _session.removeListener(_onSessionChanged);
    unawaited(_desktopsSub?.cancel() ?? Future<void>.value());
    super.dispose();
  }
}
