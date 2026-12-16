import 'dart:async';

import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_frames.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stand-in for a relay socket: the test decides when frames arrive and when
/// the connection dies, which is the whole point of injecting the connector.
class _FakeRelaySocket implements RelaySocket {
  _FakeRelaySocket({this.negotiatedProtocol = RelayProtocol.subprotocol});

  @override
  final String? negotiatedProtocol;

  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();
  final List<String> sent = <String>[];
  bool _messagesClosed = false;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<RelaySocketClose> get closed => _closed.future;

  @override
  void send(String frame) => sent.add(frame);

  @override
  Future<void> close([int? code, String? reason]) async {
    _complete(RelaySocketClose(code: code, reason: reason));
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
  }) {
    connection = RelayConnection(
      resolveTarget: (deviceId) async => RelayTarget(
        socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
        accessToken: 'access-token',
      ),
      connector: (uri, {headers = const {}, protocols = const []}) async {
        connectCalls.add(uri);
        lastHeaders = headers;
        lastProtocols = protocols.toList(growable: false);
        final socket = _FakeRelaySocket(negotiatedProtocol: negotiatedProtocol);
        sockets.add(socket);
        return socket;
      },
      helloTimeout: helloTimeout,
      backoff: const RelayBackoffPolicy(
        initial: Duration(milliseconds: 100),
        max: Duration(seconds: 2),
      ),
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
}
