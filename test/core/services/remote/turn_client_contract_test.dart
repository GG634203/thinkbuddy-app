import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/services/remote/relay_frames.dart';
import 'package:Kelivo/core/services/remote/turn_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// Contract tests: the fixtures are byte-identical copies of
/// `deliverables/software-company/contract/*.json`, which is the only
/// authority for frame shapes. A key set that gains or loses one field fails
/// here instead of failing at the desktop as an `extra="forbid"` rejection.
void main() {
  Map<String, dynamic> readFixture(String name) {
    final file = File('test/fixtures/remote/$name');
    expect(file.existsSync(), isTrue, reason: 'missing fixture $name');
    return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  }

  group('start_turn', () {
    test('serialises to exactly the contract key set', () {
      final fixture = readFixture('start-turn.phone.json');
      final client = RemoteTurnClient(send: (_) {});

      final frame =
          jsonDecode(
                client.buildStartTurnFrame(
                  content: '帮我看一下桌面上的 error.log 最后 20 行',
                  clientSubmissionId: '9f1c0a7e-3b2d-4c58-9a11-6d0e5b7c2f04',
                  sessionId: null,
                ),
              )
              as Map<String, dynamic>;

      // A new conversation sends session_id: null, and the frame must still
      // carry the key — the fixture does too.
      expect(
        frame.keys.toSet(),
        fixture.keys.toSet(),
        reason: 'start_turn key set drifted from the contract fixture',
      );
      expect(frame, fixture);
    });

    test('never carries turn_id', () {
      final client = RemoteTurnClient(send: (_) {});
      final frame =
          jsonDecode(
                client.buildStartTurnFrame(
                  content: 'hi',
                  clientSubmissionId: 'sub-1',
                ),
              )
              as Map<String, dynamic>;

      // StartTurnCommand has no turn_id field and forbids extras.
      expect(frame.containsKey('turn_id'), isFalse);
      expect(frame['protocol_version'], RelayProtocol.version);
      expect(frame['capability'], 'chat');
      expect(frame['session_id'], isNull);
    });

    test('reuses the same client_submission_id when retried', () {
      final sent = <String>[];
      final client = RemoteTurnClient(send: sent.add);

      client.startTurn(content: '你好', clientSubmissionId: 'sub-1');
      // A timeout retry must repeat the id, or the desktop sees a new message.
      client.startTurn(content: '你好', clientSubmissionId: 'sub-1');

      expect(sent, hasLength(2));
      expect(client.lastSubmissionId, 'sub-1');
      expect(
        (jsonDecode(sent[0]) as Map)['client_submission_id'],
        (jsonDecode(sent[1]) as Map)['client_submission_id'],
      );
    });
  });

  group('stream_event', () {
    test('parses the desktop fixture and reads seq/turn_id', () {
      final fixture = readFixture('stream-event.desktop.json');
      final client = RemoteTurnClient(send: (_) {});

      final frame = client.handleFrame(jsonEncode(fixture));

      expect(frame, isA<RemoteStreamEventFrame>());
      final event = (frame! as RemoteStreamEventFrame).event;
      expect(event.seq, 6);
      expect(event.turnId, isNotEmpty);
      expect(event.turnId, 't_5c2a90');
      expect(event.sessionId, 's_3b8d1f');
      expect(event.type, RelayFrameTypes.eventContent);
      expect(event.isDone, isFalse);
    });

    test('a done event is the end of a turn — there is no turn_done frame', () {
      final client = RemoteTurnClient(send: (_) {});
      final frame = client.handleFrame(
        jsonEncode(<String, Object?>{
          'type': 'done',
          'seq': 7,
          'turn_id': 't_5c2a90',
          'session_id': 's_3b8d1f',
          'timestamp': 1767579245.0,
          'protocol_version': '2.0',
        }),
      );

      expect((frame! as RemoteStreamEventFrame).event.isDone, isTrue);
    });

    test('advances the cursor to the max seq and never to seq + 1', () {
      final cursors = <(String, String?, int)>[];
      final client = RemoteTurnClient(
        send: (_) {},
        onCursorChanged: (turnId, sessionId, lastSeq) =>
            cursors.add((turnId, sessionId, lastSeq)),
      );

      client.handleFrame(
        '{"type":"content","seq":1,"turn_id":"t_1","session_id":"s_1",'
        '"content":"a","timestamp":1.0,"protocol_version":"2.0"}',
      );
      client.handleFrame(
        '{"type":"content","seq":2,"turn_id":"t_1","session_id":"s_1",'
        '"content":"b","timestamp":1.0,"protocol_version":"2.0"}',
      );
      // Out-of-order / replayed frame must not move the cursor backwards.
      client.handleFrame(
        '{"type":"content","seq":2,"turn_id":"t_1","session_id":"s_1",'
        '"content":"b","timestamp":1.0,"protocol_version":"2.0"}',
      );

      expect(client.lastSeq, 2);
      expect(cursors.map((c) => c.$3), <int>[1, 2]);
    });
  });

  group('subscribe_turn', () {
    test(
      'sends after_seq equal to the stored max seq, exclusive by contract',
      () {
        final sent = <String>[];
        final client = RemoteTurnClient(send: sent.add, lastSeq: 41);

        final resumed = client.resume(turnId: 't_1', afterSeq: client.lastSeq);

        expect(resumed, isTrue);
        final frame = jsonDecode(sent.single) as Map<String, dynamic>;
        expect(frame.keys.toSet(), <String>{
          'type',
          'turn_id',
          'after_seq',
          'protocol_version',
        });
        expect(frame['type'], RelayFrameTypes.subscribeTurn);
        expect(frame['turn_id'], 't_1');
        // 41 means "I have 41, start at 42".
        expect(frame['after_seq'], 41);
      },
    );

    test('refuses to resume without a turn id', () {
      final sent = <String>[];
      final client = RemoteTurnClient(send: sent.add);

      expect(client.resume(turnId: '', afterSeq: 0), isFalse);
      expect(sent, isEmpty);
    });
  });

  group('cancel_turn', () {
    test('carries command_id and no extra field', () {
      final client = RemoteTurnClient(send: (_) {});
      final frame =
          jsonDecode(
                client.buildCancelTurnFrame(turnId: 't_1', commandId: 'cmd-1'),
              )
              as Map<String, dynamic>;

      expect(frame.keys.toSet(), <String>{
        'type',
        'turn_id',
        'command_id',
        'protocol_version',
      });
      expect(frame['command_id'], 'cmd-1');
    });
  });

  group('relay.error', () {
    test('parses the relay fixture and is not a reason to disconnect', () {
      final fixture = readFixture('relay-error.relay.json');
      final frame = RelayControlFrame.tryParse(jsonEncode(fixture));

      expect(frame, isA<RelayErrorFrame>());
      final error = frame! as RelayErrorFrame;
      expect(error.code, 'device_offline');
      expect(error.detail, isNotEmpty);
    });
  });

  group('frame classification', () {
    test('a business frame is never mistaken for a relay frame', () {
      expect(
        RelayControlFrame.tryParse(
          '{"type":"content","seq":6,"turn_id":"t_5c2a90"}',
        ),
        isNull,
      );
    });

    test('malformed json degrades to "not a control frame"', () {
      expect(RelayControlFrame.tryParse('{"type":"relay.hello"'), isNull);
    });

    test('an unknown relay frame is kept, not dropped', () {
      final frame = RelayControlFrame.tryParse(
        '{"type":"relay.something_new","x":1}',
      );
      expect(frame, isA<RelayUnknownControlFrame>());
      expect((frame! as RelayUnknownControlFrame).type, 'relay.something_new');
    });
  });

  group('outbound namespace', () {
    // Hard fact #2: `relay.*` is reserved and `PHONE_MAY_SEND` upstream is
    // empty, so one such frame is answered with `1008` and the phone loses the
    // connection. The three business frames are the only things that may go
    // out, and none of them may smuggle a `relay.` type.
    test('the phone never writes a relay.* frame', () {
      final client = RemoteTurnClient(send: (_) {});
      final frames = <String>[
        client.buildStartTurnFrame(
          content: '你好',
          clientSubmissionId: '9f1c0a7e-3b2d-4c58-9a11-6d0e5b7c2f04',
        ),
        client.buildSubscribeTurnFrame(turnId: 't_5c2a90', afterSeq: 41),
        client.buildCancelTurnFrame(turnId: 't_5c2a90', commandId: 'c_1'),
      ];

      for (final frame in frames) {
        expect(frame, isNot(contains('relay.')), reason: frame);
        final type = (jsonDecode(frame) as Map<String, dynamic>)['type'];
        expect(
          <String>[
            RelayFrameTypes.startTurn,
            RelayFrameTypes.subscribeTurn,
            RelayFrameTypes.cancelTurn,
          ],
          contains(type),
          reason: frame,
        );
      }
    });
  });
}
