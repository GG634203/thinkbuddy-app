import 'dart:io';

import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a platform socket error is reported as abnormal closure (1006)', () {
    // dart:io exposes closeCode == 1002 after an error event on the platform
    // WebSocket (websocket_impl.dart onError branch). Passing that through
    // would make RelayClosePolicy treat a network drop as a protocol
    // violation and stop with no retry.
    expect(
      socketErrorCloseCode(
        const SocketException('Connection reset by peer'),
        platformCloseCode: 1002,
      ),
      1006,
    );
    expect(
      socketErrorCloseCode(
        const TlsException('connection terminated'),
        platformCloseCode: 1002,
      ),
      1006,
    );
  });

  test('a frame-decoder FormatException keeps the platform close code', () {
    expect(
      socketErrorCloseCode(
        const FormatException('invalid frame'),
        platformCloseCode: 1007,
      ),
      1007,
    );
  });

  test('a socket error maps to backoff reconnect, never to stop', () {
    final code = socketErrorCloseCode(
      const SocketException('reset'),
      platformCloseCode: 1002,
    );
    expect(RelayClosePolicy.actionFor(code), RelayCloseAction.reconnectWithBackoff);
  });
}
