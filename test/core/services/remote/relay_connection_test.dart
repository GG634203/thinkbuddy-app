import 'dart:async';

import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_frames.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stand-in for a relay socket: the test decides when frames arrive and when
/// the connection dies, which is the whole point of injecting the connector.
class _FakeRelaySocket implements RelaySocket {
  _FakeRelaySocket({
    this.negotiatedProtocol = RelayProtocol.subprotocol,
    this.deferClosed = false,
  });

  @override
  final String? negotiatedProtocol;

  /// When true, [close] hands the close frame off but leaves `closed` pending
  /// until [finishClose] is called — a peer that is slow to acknowledge.
  final bool deferClosed;

  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();
  final List<String> sent = <String>[];
  RelaySocketClose? _pendingClose;
  bool _messagesClosed = false;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<RelaySocketClose> get closed => _closed.future;

  @override
  void send(String frame) => sent.add(frame);

  @override
  Future<void> close([int? code, String? reason]) async {
    final pending = RelaySocketClose(code: code, reason: reason);
    if (deferClosed && !_closed.isCompleted) {
      _pendingClose = pending;
      return;
    }
    _complete(pending);
  }

  /// Completes a close deferred by [deferClosed].
  void finishClose() {
    final pending = _pendingClose;
    if (pending == null) return;
    _pendingClose = null;
    _complete(pending);
  }

  /// Simulates the relay closing the socket with [code].
  void serverClose(int code, [String reason = '']) {
    _complete(RelaySocketClose(code: code, reason: reason));
  }

  void emit(String raw) {
    if (!_messages.isClosed) _messages.add(raw);
  }

  void _complete(RelaySocketClose close) {
    if (!_closed.isCompleted) _closed.complete(close);
    if (!_messagesClosed) {
      _messagesClosed = true;
      unawaited(_messages.close());
    }
  }
}

class _Harness {
  _Harness({
    Duration helloTimeout = RelayConnection.defaultHelloTimeout,
    this.negotiatedProtocol = RelayProtocol.subprotocol,
    this.deferClosed = false,
    Duration closeWaitTimeout = const Duration(seconds: 3),
    Duration Function(String deviceId)? resolveDelay,
  }) {
    connection = RelayConnection(
      resolveTarget: (deviceId) async {
        final delay = resolveDelay?.call(deviceId);
        if (delay != null && delay > Duration.zero) {
          await Future<void>.delayed(delay);
        }
        return RelayTarget(
          socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
          accessToken: 'access-token',
        );
      },
      connector: (uri, {headers = const {}, protocols = const []}) async {
        connectCalls.add(uri);
        lastHeaders = headers;
        lastProtocols = protocols.toList(growable: false);
        final socket = _FakeRelaySocket(
          negotiatedProtocol: negotiatedProtocol,
          deferClosed: deferClosed,
        );
        sockets.add(socket);
        return socket;
      },
      helloTimeout: helloTimeout,
      backoff: const RelayBackoffPolicy(
        initial: Duration(milliseconds: 100),
        max: Duration(seconds: 2),
      ),
      closeWaitTimeout: closeWaitTimeout,
    );
  }

  late final RelayConnection connection;
  final List<Uri> connectCalls = <Uri>[];
  final List<_FakeRelaySocket> sockets = <_FakeRelaySocket>[];
  Map<String, String> lastHeaders = const <String, String>{};
  List<String> lastProtocols = const <String>[];

  /// What the socket reports on the handshake response. `null` is the normal
  /// case against this relay: it never echoes the header back.
  final String? negotiatedProtocol;

  /// Whether sockets created by this harness defer `closed` after `close()`.
  final bool deferClosed;

  _FakeRelaySocket get socket => sockets.last;

  void deliverHello() {
    socket.emit(
      '{"type":"relay.hello","pod":"relay-7d8f9c-x2k4p","conn_id":"c-1",'
      '"server_time":1767579244}',
    );
  }
}

void main() {
  test('a socket that never sends hello is Failed after the 5s deadline', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      // Socket is open, but "open" is not "ready".
      expect(harness.connection.state, RemoteConnState.transportOpen);
      expect(RelayConnection.defaultHelloTimeout, const Duration(seconds: 5));

      async.elapse(const Duration(milliseconds: 4900));
      expect(harness.connection.state, RemoteConnState.transportOpen);

      async.elapse(const Duration(milliseconds: 200));
      expect(harness.connection.state, RemoteConnState.failed);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('1001 reconnects immediately, without waiting for the backoff', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.deliverHello();
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.ready);

      harness.socket.serverClose(1001);
      async.flushMicrotasks();

      // Second dial happened with no timer elapsed.
      expect(harness.connectCalls, hasLength(2));
      expect(harness.connection.state, isNot(RemoteConnState.backoff));
      expect(harness.connection.state, isNot(RemoteConnState.blocked));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('4029 blocks and refuses every later connection attempt', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      harness.socket.serverClose(4029);
      async.flushMicrotasks();

      expect(harness.connection.state, RemoteConnState.blocked);
      expect(harness.connection.isBlocked, isTrue);

      // A minute of silence: the acceptance criterion counts relay access-log
      // entries, so zero new dials is the observable.
      async.elapse(const Duration(seconds: 60));
      expect(harness.connectCalls, hasLength(1));

      // Explicit calls must stay no-ops while blocked.
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(1));

      // Clearing the block is the only way back.
      harness.connection.clearBlock();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(2));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('1013 backs off further than 1011', () {
    const policy = RelayBackoffPolicy();

    final normal = policy.delayForAttempt(3);
    final overloaded = policy.delayForAttempt(3, extended: true);

    expect(overloaded, greaterThan(normal));
  });

  test('close codes that mean stop never dial again', () {
    for (final code in <int>[1000, 1002, 1008, 1009, 4001]) {
      fakeAsync((async) {
        final harness = _Harness();
        harness.connection.connect('m_desktop');
        async.flushMicrotasks();
        harness.socket.serverClose(code);
        async.flushMicrotasks();

        async.elapse(const Duration(seconds: 30));
        expect(
          harness.connectCalls,
          hasLength(1),
          reason: 'close code $code must not reconnect',
        );
        expect(harness.connection.state, RemoteConnState.idle);

        harness.connection.dispose();
        async.flushMicrotasks();
      });
    }
  });

  test('4003 stops without minting a new ticket and asks for re-pairing', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.socket.serverClose(4003);
      async.flushMicrotasks();

      // No reconnect -> the resolver (which exchanges a ticket) is never called
      // again.
      async.elapse(const Duration(seconds: 30));
      expect(harness.connectCalls, hasLength(1));
      expect(harness.connection.isPairingRevoked, isTrue);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test(
    'a transport death (1006) is retried, because that is airplane mode',
    () {
      fakeAsync((async) {
        final harness = _Harness();
        harness.connection.connect('m_desktop');
        async.flushMicrotasks();
        harness.deliverHello();
        async.flushMicrotasks();

        harness.socket.serverClose(1006);
        async.flushMicrotasks();
        expect(harness.connection.state, RemoteConnState.backoff);

        async.elapse(const Duration(milliseconds: 150));
        expect(harness.connectCalls, hasLength(2));

        harness.connection.dispose();
        async.flushMicrotasks();
      });
    },
  );

  test('business frames only flow in ready, and carry no translation', () {
    fakeAsync((async) {
      final harness = _Harness();
      final received = <String>[];
      harness.connection.businessFrames.listen(received.add);

      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      // Nothing may be sent before hello: the relay would queue it with no
      // subscriber.
      expect(harness.connection.send('{"type":"start_turn"}'), isFalse);
      expect(harness.socket.sent, isEmpty);

      harness.deliverHello();
      async.flushMicrotasks();

      // A business frame is forwarded byte-for-byte, field names untouched.
      const frame =
          '{"type":"content","seq":6,"turn_id":"t_5c2a90","session_id":'
          '"s_3b8d1f","content":"hi","timestamp":1767579244.812,'
          '"protocol_version":"2.0"}';
      harness.socket.emit(frame);
      async.flushMicrotasks();

      expect(received, <String>[frame]);

      expect(harness.connection.send('{"type":"cancel_turn"}'), isTrue);
      expect(harness.socket.sent, hasLength(1));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('the handshake carries bearer token and relay.v1 subprotocol', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      expect(harness.lastHeaders['authorization'], 'Bearer access-token');
      expect(harness.lastProtocols, <String>[RelayProtocol.subprotocol]);
      expect(
        harness.connectCalls.single.toString(),
        'wss://relay.test/ws/phone?d=m_desktop',
      );

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('relay.error before hello fails fast instead of waiting 5s', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      harness.socket.emit(
        '{"type":"relay.error","code":"device_offline","detail":"not on pod"}',
      );
      async.flushMicrotasks();

      expect(harness.connection.state, RemoteConnState.failed);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  // The relay handshake for a revoked phone sends `relay.error` FIRST and then
  // closes with 4003. Handling only the close loses the revocation because the
  // error frame has already torn the socket down (`_onClosed` ignores it).
  test('relay.error pairing_revoked before hello revokes without retry', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.transportOpen);

      harness.socket.emit(
        '{"type":"relay.error","code":"pairing_revoked",'
        '"detail":"pairing revoked"}',
      );
      async.flushMicrotasks();

      expect(harness.connection.isPairingRevoked, isTrue);
      expect(harness.connection.state, RemoteConnState.idle);

      // The relay's follow-up 4003 is harmless: the socket is already gone.
      harness.socket.serverClose(4003, 'pairing_revoked');
      async.flushMicrotasks();
      expect(harness.connection.isPairingRevoked, isTrue);
      expect(harness.connection.state, RemoteConnState.idle);

      // No backoff retry is scheduled, and connect() stays a no-op.
      async.elapse(const Duration(seconds: 30));
      expect(harness.connectCalls, hasLength(1));
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(1));
      expect(harness.connection.state, RemoteConnState.idle);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('relay.error pairing_revoked while ready tears down and revokes', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.deliverHello();
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.ready);

      harness.socket.emit('{"type":"relay.error","code":"pairing_revoked"}');
      async.flushMicrotasks();

      expect(harness.connection.isPairingRevoked, isTrue);
      expect(harness.connection.state, RemoteConnState.idle);
      expect(harness.connection.send('{}'), isFalse);

      harness.socket.serverClose(4003, 'pairing_revoked');
      async.flushMicrotasks();
      async.elapse(const Duration(seconds: 30));
      expect(harness.connectCalls, hasLength(1));
      expect(harness.connection.state, RemoteConnState.idle);

      harness.connection.clearPairingRevoked();
      expect(harness.connection.isPairingRevoked, isFalse);
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(2));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('other relay.error codes still only forward the control frame', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.deliverHello();
      async.flushMicrotasks();

      harness.socket.emit(
        '{"type":"relay.error","code":"device_offline","detail":"not on pod"}',
      );
      async.flushMicrotasks();

      expect(harness.connection.isPairingRevoked, isFalse);
      expect(harness.connection.state, RemoteConnState.ready);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  // §6 trap 2: the relay lets a missing `Sec-WebSocket-Protocol` through and
  // assumes `relay.v1`, so "the socket opened" proves nothing about which
  // protocol the two sides agreed on. Both outcomes are pinned here.
  test('a handshake that echoes no subprotocol is still usable', () {
    fakeAsync((async) {
      final harness = _Harness(negotiatedProtocol: null);
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      // We asked for relay.v1; the relay's Spring handler does not echo it.
      expect(harness.lastProtocols, <String>[RelayProtocol.subprotocol]);
      expect(harness.socket.negotiatedProtocol, isNull);
      expect(harness.connection.state, RemoteConnState.transportOpen);

      harness.deliverHello();
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.ready);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('a different subprotocol fails the attempt and is not retried', () {
    fakeAsync((async) {
      final harness = _Harness(negotiatedProtocol: 'relay.v2');
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();

      // Never `ready`: frames would be encoded by rules we do not implement.
      expect(harness.connection.state, RemoteConnState.failed);
      expect(harness.socket.sent, isEmpty);

      // A version mismatch does not heal by waiting, so no dial is scheduled.
      async.elapse(const Duration(seconds: 30));
      expect(harness.connectCalls, hasLength(1));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  // §1 欠账 1: `4003` must keep the connection silent across retries. Only a
  // successful re-pair or an unpair may clear the flag — `connect()` must not.
  test('4003 keeps refusing retries until the pairing is cleared', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.socket.serverClose(4003);
      async.flushMicrotasks();
      expect(harness.connection.isPairingRevoked, isTrue);

      // A user "retry" tap goes through connect(): still zero new dials and
      // the pairing-revoked flag stays true so the UI keeps the repair prompt.
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(1));
      expect(harness.connection.isPairingRevoked, isTrue);

      async.elapse(const Duration(seconds: 30));
      expect(harness.connectCalls, hasLength(1));
      expect(harness.connection.isPairingRevoked, isTrue);

      // Only clearing the flag (re-pair / unpair) lets a new dial happen.
      harness.connection.clearPairingRevoked();
      expect(harness.connection.isPairingRevoked, isFalse);
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(2));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  // §1 欠账 2: the ordinary backoff ceiling is 8s (1,2,4,8,8,8…), while 1013
  // keeps its own 60s ceiling.
  test('ordinary backoff tops out at 8s and 1013 at 60s', () {
    const policy = RelayBackoffPolicy();

    expect(
      List<Duration>.generate(6, (attempt) => policy.delayForAttempt(attempt)),
      const <Duration>[
        Duration(seconds: 1),
        Duration(seconds: 2),
        Duration(seconds: 4),
        Duration(seconds: 8),
        Duration(seconds: 8),
        Duration(seconds: 8),
      ],
    );
    expect(policy.delayForAttempt(20), const Duration(seconds: 8));

    expect(
      List<Duration>.generate(
        7,
        (attempt) => policy.delayForAttempt(attempt, extended: true),
      ),
      const <Duration>[
        Duration(seconds: 3),
        Duration(seconds: 6),
        Duration(seconds: 12),
        Duration(seconds: 24),
        Duration(seconds: 48),
        Duration(seconds: 60),
        Duration(seconds: 60),
      ],
    );
    expect(
      policy.delayForAttempt(20, extended: true),
      const Duration(seconds: 60),
    );
  });

  // §3 判据: when switching desktops the old socket must have finished closing
  // before the next one dials, so concurrent sockets per account peak at 1.
  test('a switch waits for the old socket to finish closing before dialling', () {
    fakeAsync((async) {
      final harness = _Harness(deferClosed: true);
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.deliverHello();
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.ready);

      final oldSocket = harness.socket;
      harness.connection.connect('m_other');
      async.flushMicrotasks();

      // close() returned, but the old socket's `closed` has not completed yet.
      expect(harness.connectCalls, hasLength(1));
      expect(harness.connectCalls.single.toString(), contains('d=m_desktop'));

      // A little time passes: still no second dial.
      async.elapse(const Duration(milliseconds: 500));
      expect(harness.connectCalls, hasLength(1));

      oldSocket.finishClose();
      async.flushMicrotasks();

      expect(harness.connectCalls, hasLength(2));
      expect(harness.connectCalls.last.toString(), contains('d=m_other'));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  // P1-4: `switchDevice` awaits `disconnect()` and immediately `connect()`s
  // the new desktop. The old attempt may still be awaiting ticket resolution;
  // that must not swallow the new dial.
  test('a switch race does not swallow the new dial while the old resolve is pending', () {
    fakeAsync((async) {
      final harness = _Harness(
        resolveDelay: (deviceId) => deviceId == 'm_a'
            ? const Duration(milliseconds: 100)
            : Duration.zero,
      );
      harness.connection.connect('m_a');
      async.flushMicrotasks();
      // A is still resolving its ticket: no socket yet.
      expect(harness.connectCalls, isEmpty);

      unawaited(harness.connection.disconnect());
      unawaited(harness.connection.connect('m_b'));
      async.flushMicrotasks();

      expect(harness.connectCalls, hasLength(1));
      expect(harness.connectCalls.single.toString(), contains('d=m_b'));
      expect(harness.connection.state, RemoteConnState.transportOpen);

      harness.deliverHello();
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.ready);

      // A's delayed resolve finishes now: it must be dropped without dialling
      // or disturbing B's ready socket.
      async.elapse(const Duration(milliseconds: 200));
      expect(harness.connectCalls, hasLength(1));
      expect(harness.sockets, hasLength(1));
      expect(harness.connection.state, RemoteConnState.ready);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('disconnect after a completed connect does not block the next dial', () {
    fakeAsync((async) {
      final harness = _Harness();
      harness.connection.connect('m_a');
      async.flushMicrotasks();
      harness.deliverHello();
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.ready);

      unawaited(harness.connection.disconnect());
      async.flushMicrotasks();
      expect(harness.connection.state, RemoteConnState.idle);

      harness.connection.connect('m_b');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(2));
      expect(harness.connectCalls.last.toString(), contains('d=m_b'));
      expect(harness.connection.state, RemoteConnState.transportOpen);

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });

  test('a close that never finishes is bounded by closeWaitTimeout', () {
    fakeAsync((async) {
      final harness = _Harness(
        deferClosed: true,
        closeWaitTimeout: const Duration(seconds: 3),
      );
      harness.connection.connect('m_desktop');
      async.flushMicrotasks();
      harness.deliverHello();
      async.flushMicrotasks();

      harness.connection.connect('m_other');
      async.flushMicrotasks();
      expect(harness.connectCalls, hasLength(1));

      // Just before the deadline, still holding back the next dial.
      async.elapse(const Duration(milliseconds: 2900));
      expect(harness.connectCalls, hasLength(1));

      // After the ceiling the switch proceeds rather than stalling forever.
      async.elapse(const Duration(milliseconds: 200));
      expect(harness.connectCalls, hasLength(2));

      harness.connection.dispose();
      async.flushMicrotasks();
    });
  });
}
