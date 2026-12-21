import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/services/remote/file_tunnel_client.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stand-in for `/ws/phone`: the test decides what arrives.
class _FakeRelaySocket implements RelaySocket {
  final StreamController<String> _messages = StreamController<String>();
  final Completer<RelaySocketClose> _closed = Completer<RelaySocketClose>();

  final List<String> sent = <String>[];

  @override
  String? get negotiatedProtocol => null;

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<RelaySocketClose> get closed => _closed.future;

  @override
  void send(String frame) => sent.add(frame);

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_closed.isCompleted) {
      _closed.complete(RelaySocketClose(code: code, reason: reason));
    }
    // A single-subscription controller's `close()` future only completes once
    // a listener drains it, and the pure helper tests never dial a socket.
    if (!_messages.isClosed) unawaited(_messages.close());
  }

  void emit(String raw) {
    if (!_messages.isClosed) _messages.add(raw);
  }
}

Future<void> settle([int rounds = 40]) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

String _hello() =>
    '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1",'
    '"server_time":1767579244}';

/// One `stream_event` frame, shaped like the desktop's chat history rows.
String _frame({
  required int seq,
  required String type,
  String turnId = 't_1',
  String sessionId = 's_1',
  String content = '',
  String stage = '',
  Map<String, Object?> metadata = const <String, Object?>{},
}) => jsonEncode(<String, Object?>{
  'type': type,
  'seq': seq,
  'turn_id': turnId,
  'session_id': sessionId,
  if (content.isNotEmpty) 'content': content,
  if (stage.isNotEmpty) 'stage': stage,
  'timestamp': 1767579244.812,
  'metadata': metadata,
  'protocol_version': '2.0',
});

const String _wsId = 'ws_270fa4f1ffff5cfd938eb090972a208c';
const String _docxName = '银川旅行攻略_3天2晚_冬季版.docx';
const String _docxRel =
    'outputs/chat/unified_1797851753519_1b89416d/'
    'turn_1797851767480_efccfaa990/银川旅行攻略_3天2晚_冬季版.docx';
const String _docxMime =
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
const String _itemUrl =
    '/files/workspace-items/$_wsId/wsi_352161f599125e868f18ad6dbff3cca1?dt_workspace=';
const String _xlsxName = '行程预算表.xlsx';
const String _xlsxRel =
    'outputs/chat/unified_1797851753519_1b89416d/'
    'turn_1797851767480_efccfaa990/行程预算表.xlsx';
const String _xlsxUrl =
    '/files/workspace-items/$_wsId/wsi_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa?dt_workspace=';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository repository;
  late _FakeRelaySocket socket;

  RemoteSessionService buildService() => RemoteSessionService(
    repository: repository,
    ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
    tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
    platformToken: () async => null,
    resolveTarget: (deviceId) async => RelayTarget(
      socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
      accessToken: 'access-token',
    ),
    connector: (uri, {headers = const {}, protocols = const []}) async => socket,
  );

  Future<RemoteSessionService> readyService() async {
    final service = buildService();
    await service.connect('m_desktop');
    await settle();
    socket.emit(_hello());
    await settle();
    expect(service.state, RemoteConnState.ready);
    return service;
  }

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = RemoteRepository(database);
    socket = _FakeRelaySocket();
    await repository.upsertDesktop(
      deviceId: 'm_desktop',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
  });

  tearDown(() async {
    await socket.close(1000, 'test_done');
    await database.close();
  });

  test('mixed stream: only content reaches the answer; process, tools and '
      'generated files stay layered and deduplicated', () async {
    final service = await readyService();
    addTearDown(service.dispose);
    await service.send('在桌面给我生成一份去银川的旅游攻略');
    await settle();

    expect(service.messages, hasLength(1));
    expect(service.messages.single.fromUser, isTrue);

    const queryLine = 'Query: 在桌面给我生成一份去银川的旅游攻略';
    const retrieveLine = "Retrieving from knowledge base '初中教材'...";
    const searchLine = "Searching KB '初中教材' with query: 银川旅游攻略";
    const webSearchCallId = 'chat-loop-0-tool-0-d4b412f7dd';
    const execCallId = 'chat-loop-0-tool-1-5e1a90c3ab';
    const presentCallId = 'chat-loop-0-tool-2-77cc12aa90';

    final events = <String>[
      _frame(
        seq: 1,
        type: 'session',
        metadata: const {'session_id': 's_1', 'turn_id': 't_1'},
      ),
      _frame(seq: 2, type: 'stage_start', stage: 'responding'),
      // The desktop sends the same `Query:` line twice; only one may survive.
      _frame(
        seq: 3,
        type: 'progress',
        content: queryLine,
        metadata: const {
          'phase': 'responding',
          'label': '检索',
          'call_kind': 'rag_retrieval',
          'trace_kind': 'call_status',
        },
      ),
      _frame(
        seq: 4,
        type: 'progress',
        content: queryLine,
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 5,
        type: 'progress',
        content: 'HTTP Request: POST https://kb.example.test/retrieve',
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 6,
        type: 'progress',
        content: retrieveLine,
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 7,
        type: 'progress',
        content: searchLine,
        metadata: const {'call_kind': 'rag_retrieval', 'phase': 'responding'},
      ),
      _frame(
        seq: 8,
        type: 'thinking',
        content: 'The',
        metadata: const {'call_kind': 'agent_loop_round', 'label': '探索'},
      ),
      _frame(
        seq: 9,
        type: 'thinking',
        content: ' user wants a 3-day Yinchuan itinerary.',
        metadata: const {'call_kind': 'agent_loop_round'},
      ),
      _frame(
        seq: 10,
        type: 'content',
        content: '## 银川旅行攻略\n\n',
        metadata: const {'call_kind': 'agent_loop_round'},
      ),
      _frame(
        seq: 11,
        type: 'content',
        content: '第一天：西夏王陵。',
        metadata: const {'call_kind': 'agent_loop_round'},
      ),
      _frame(
        seq: 12,
        type: 'tool_call',
        content: 'web_search',
        metadata: const {
          'args': {
            'query': '银川旅游攻略 西夏王陵 冬季',
            'output_dir': '/tmp/ignored',
          },
          'call_id': webSearchCallId,
          'label': '调用工具',
          'call_kind': 'tool_planning',
        },
      ),
      _frame(
        seq: 13,
        type: 'tool_result',
        content: '搜索结果：1. 西夏王陵冬季开放时间…（1747 字）',
        metadata: const {
          'tool': 'web_search',
          'call_id': webSearchCallId,
          'tool_call_id': webSearchCallId,
          'tool_name': 'web_search',
          'iteration_index': 0,
          'tool_metadata': {
            'results': [
              {'title': '西夏王陵', 'url': 'https://example.test/x'},
            ],
          },
        },
      ),
      _frame(
        seq: 14,
        type: 'tool_call',
        content: 'exec',
        metadata: const {
          'args': {
            'code': 'write_docx(path, "银川")\nsecond line must not show',
            'output_dir': 'outputs/chat',
          },
          'call_id': execCallId,
          'call_kind': 'tool_planning',
        },
      ),
      // Legacy `artifacts[]`: same file, but no workspace_id yet.
      _frame(
        seq: 15,
        type: 'tool_result',
        content: 'OK',
        metadata: const {
          'tool': 'exec',
          'call_id': execCallId,
          'tool_call_id': execCallId,
          'tool_name': 'exec',
          'tool_metadata': {
            'artifacts': [
              {
                'filename': _docxName,
                'relative_path': _docxRel,
                'url': _itemUrl,
                'size_bytes': 44686,
                'mime_type': _docxMime,
              },
            ],
          },
        },
      ),
      _frame(
        seq: 16,
        type: 'tool_call',
        content: 'workspace_present',
        metadata: const {
          'args': {'title': '银川旅行攻略 · 3天2晚（冬季版）'},
          'call_id': presentCallId,
          'call_kind': 'tool_planning',
        },
      ),
      // `workspace_items[]` repeats the docx (now with workspace_id) and adds
      // the spreadsheet. The docx must appear once, upgraded to downloadable.
      _frame(
        seq: 17,
        type: 'tool_result',
        content: '已保存 2 个文件',
        metadata: const {
          'tool': 'workspace_present',
          'call_id': presentCallId,
          'tool_call_id': presentCallId,
          'tool_name': 'workspace_present',
          'tool_metadata': {
            'workspace_items': [
              {
                'workspace_id': _wsId,
                'workspace_item_id': 'wsi_352161f599125e868f18ad6dbff3cca1',
                'relative_path': _docxRel,
                'filename': _docxName,
                'mime_type': _docxMime,
                'size_bytes': 44686,
                'sha256': '1fd739',
                'url': _itemUrl,
                'title': '银川旅行攻略 · 3天2晚（冬季版）',
                'caption': '含行程、交通与住宿建议',
              },
              {
                'workspace_id': _wsId,
                'workspace_item_id': 'wsi_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
                'relative_path': _xlsxRel,
                'filename': _xlsxName,
                'mime_type':
                    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
                'size_bytes': 12032,
                'url': _xlsxUrl,
                'title': '行程预算表',
              },
            ],
          },
        },
      ),
      _frame(
        seq: 18,
        type: 'content',
        content: '第二天：沙湖。',
        metadata: const {'call_kind': 'agent_loop_round'},
      ),
      // `result` repeats the whole final answer; it must never be appended.
      _frame(
        seq: 19,
        type: 'result',
        metadata: const {
          'response': '## 银川旅行攻略\n\n第一天：西夏王陵。第二天：沙湖。整段最终回答',
        },
      ),
      _frame(
        seq: 20,
        type: 'done',
        metadata: const {
          'status': 'completed',
          'error_code': '',
          'retryable': false,
          'usage_summary': {'total_tokens': 1234},
        },
      ),
    ];
    for (final raw in events) {
      socket.emit(raw);
    }
    await settle();

    final messages = service.messages;
    expect(messages, hasLength(2));
    final assistant = messages[1];
    expect(assistant.id, 'a:t_1');
    expect(assistant.fromUser, isFalse);
    expect(assistant.isError, isFalse);

    // Answer: content events only, in order.
    expect(assistant.text, '## 银川旅行攻略\n\n第一天：西夏王陵。第二天：沙湖。');
    expect(assistant.text, isNot(contains('Query:')));
    expect(assistant.text, isNot(contains('Retrieving')));
    expect(assistant.text, isNot(contains('Searching KB')));
    expect(assistant.text, isNot(contains('HTTP Request')));
    expect(assistant.text, isNot(contains('搜索结果')));
    expect(assistant.text, isNot(contains('Turn cancelled')));
    expect(assistant.text, isNot(contains('整段最终回答')));
    expect(assistant.text, isNot(contains('银川冬季三日游攻略')));

    // Thinking tokens accumulate into one folded string.
    expect(
      assistant.thinking,
      'The user wants a 3-day Yinchuan itinerary.',
    );

    // Progress: duplicate `Query:` collapsed, HTTP plumbing filtered.
    expect(assistant.progress, const [queryLine, retrieveLine, searchLine]);

    // Tools: paired with their results, summaries are first lines only.
    expect(assistant.tools, hasLength(3));
    expect(assistant.tools.map((tool) => tool.name), const [
      'web_search',
      'exec',
      'workspace_present',
    ]);
    expect(assistant.tools.every((tool) => tool.done), isTrue);
    expect(assistant.tools[0].id, webSearchCallId);
    expect(assistant.tools[0].summary, '银川旅游攻略 西夏王陵 冬季');
    expect(assistant.tools[0].resultSummary, startsWith('搜索结果：1. 西夏王陵'));
    expect(assistant.tools[1].summary, 'write_docx(path, "银川")');
    expect(assistant.tools[1].summary, isNot(contains('second line')));
    expect(assistant.tools[2].summary, '银川旅行攻略 · 3天2晚（冬季版）');

    // Attachments: artifact + workspace item for the same docx collapse into
    // one downloadable entry; order of appearance is kept.
    expect(assistant.attachments, hasLength(2));
    final docx = assistant.attachments[0];
    expect(docx.filename, _docxName);
    expect(docx.workspaceId, _wsId);
    expect(docx.relativePath, _docxRel);
    expect(docx.sizeBytes, 44686);
    expect(docx.mimeType, _docxMime);
    expect(docx.url, _itemUrl);
    expect(docx.title, '银川旅行攻略 · 3天2晚（冬季版）');
    expect(docx.downloadable, isTrue);
    expect(
      docx.virtualPath,
      '/__tb_workspace/$_wsId/$_docxRel',
    );
    final xlsx = assistant.attachments[1];
    expect(xlsx.filename, _xlsxName);
    expect(xlsx.workspaceId, _wsId);
    expect(xlsx.relativePath, _xlsxRel);
    expect(xlsx.sizeBytes, 12032);
    expect(xlsx.downloadable, isTrue);

    // Terminal state.
    expect(assistant.streaming, isFalse);
    expect(assistant.status, RemoteTurnStatus.completed);
    expect(assistant.errorText, isEmpty);
    expect(assistant.phase, RemoteTurnPhase.writing);
  });

  test('cancelled turn: error(cancelled) + done(cancelled) render as a '
      'cancelled status, never as answer text or an error bubble', () async {
    final service = await readyService();
    addTearDown(service.dispose);
    await service.send('在桌面给我生成一份去银川的旅游攻略');
    await settle();

    for (final raw in <String>[
      _frame(
        seq: 1,
        type: 'session',
        metadata: const {'session_id': 's_1', 'turn_id': 't_cancel'},
      ),
      _frame(
        seq: 2,
        type: 'stage_start',
        turnId: 't_cancel',
        stage: 'responding',
      ),
      _frame(
        seq: 3,
        turnId: 't_cancel',
        type: 'progress',
        content: 'Query: 在桌面给我生成一份去银川的旅游攻略',
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 4,
        turnId: 't_cancel',
        type: 'progress',
        content: "Retrieving from knowledge base '初中教材'...",
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 5,
        turnId: 't_cancel',
        type: 'progress',
        content: 'Retrieved 23577 characters of grounded context.',
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 6,
        turnId: 't_cancel',
        type: 'progress',
        content: 'Retrieve complete (23577 chars)',
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(
        seq: 7,
        type: 'error',
        turnId: 't_cancel',
        content: 'Turn cancelled',
        metadata: const {
          'turn_terminal': true,
          'status': 'cancelled',
          'error_code': '',
          'retryable': false,
        },
      ),
      _frame(
        seq: 8,
        type: 'done',
        turnId: 't_cancel',
        metadata: const {
          'status': 'cancelled',
          'error_code': '',
          'retryable': false,
        },
      ),
    ]) {
      socket.emit(raw);
    }
    await settle();

    final messages = service.messages;
    expect(messages, hasLength(2));
    expect(messages.where((message) => message.isError), isEmpty);
    final assistant = messages[1];
    expect(assistant.id, 'a:t_cancel');
    expect(assistant.text, isEmpty);
    expect(assistant.text, isNot(contains('Turn cancelled')));
    expect(assistant.status, RemoteTurnStatus.cancelled);
    expect(assistant.streaming, isFalse);
    expect(assistant.isError, isFalse);
    expect(assistant.errorText, isEmpty);
    expect(assistant.progress, hasLength(4));
    // The cancelled turn released the composer.
    expect(service.canSend, isTrue);
  });

  test('replayed seq is ignored for every layer', () async {
    final service = await readyService();
    addTearDown(service.dispose);

    socket.emit(_frame(seq: 1, turnId: 't_rep', type: 'content', content: '甲'));
    await settle();
    // Same seq again: a redelivery must not double text or thinking.
    socket.emit(_frame(seq: 1, turnId: 't_rep', type: 'content', content: '甲'));
    await settle();
    socket.emit(
      _frame(seq: 2, turnId: 't_rep', type: 'thinking', content: '想'),
    );
    socket.emit(
      _frame(seq: 2, turnId: 't_rep', type: 'thinking', content: '想'),
    );
    await settle();
    socket.emit(
      _frame(seq: 3, turnId: 't_rep', type: 'progress', content: 'Query: 甲'),
    );
    socket.emit(
      _frame(seq: 3, turnId: 't_rep', type: 'progress', content: 'Query: 甲'),
    );
    await settle();
    socket.emit(_frame(seq: 4, turnId: 't_rep', type: 'content', content: '乙'));
    socket.emit(_frame(seq: 5, turnId: 't_rep', type: 'done'));
    await settle();

    final assistant = service.messages.single;
    expect(assistant.text, '甲乙');
    expect(assistant.thinking, '想');
    expect(assistant.progress, const ['Query: 甲']);
    expect(assistant.streaming, isFalse);
    // `done` with no status counts as completed.
    expect(assistant.status, RemoteTurnStatus.completed);
  });

  test('failed turn keeps the error text and does not raise isError', () async {
    final service = await readyService();
    addTearDown(service.dispose);

    socket.emit(
      _frame(seq: 1, turnId: 't_fail', type: 'content', content: '部分回答'),
    );
    socket.emit(
      _frame(
        seq: 2,
        turnId: 't_fail',
        type: 'error',
        content: 'Model error: context too long',
        metadata: const {
          'turn_terminal': true,
          'status': 'failed',
          'error_code': 'model_error',
          'retryable': false,
        },
      ),
    );
    socket.emit(
      _frame(
        seq: 3,
        turnId: 't_fail',
        type: 'done',
        metadata: const {'status': 'failed', 'error_code': 'model_error'},
      ),
    );
    await settle();

    final assistant = service.messages.single;
    expect(assistant.text, '部分回答');
    expect(assistant.status, RemoteTurnStatus.failed);
    expect(assistant.errorText, 'Model error: context too long');
    expect(assistant.streaming, isFalse);
    expect(assistant.isError, isFalse);
  });

  test('two turns in a row stay in separate bubbles', () async {
    final service = await readyService();
    addTearDown(service.dispose);

    await service.send('第一问');
    await settle();
    socket.emit(_frame(seq: 1, turnId: 't_a', type: 'content', content: '第一答'));
    socket.emit(
      _frame(seq: 2, turnId: 't_a', type: 'done', metadata: const {'status': 'completed'}),
    );
    await settle();
    expect(service.canSend, isTrue);

    await service.send('第二问');
    await settle();
    socket.emit(_frame(seq: 1, turnId: 't_b', type: 'content', content: '第二答'));
    socket.emit(
      _frame(seq: 2, turnId: 't_b', type: 'done', metadata: const {'status': 'completed'}),
    );
    await settle();

    final messages = service.messages;
    expect(messages.map((message) => message.id).toList(), [
      startsWith('u:'),
      'a:t_a',
      startsWith('u:'),
      'a:t_b',
    ]);
    expect(messages[1].text, '第一答');
    expect(messages[3].text, '第二答');
  });

  test('workspace virtual path: slashes kept, non-ASCII and space encoded once',
      () {
    const ws = 'ws_270fa4f1ffff5cfd938eb090972a208c';
    const rel = 'outputs/chat/unified_1/turn_2/银川 旅行%攻略.docx';
    final raw = remoteWorkspaceVirtualPath(ws, rel);
    expect(raw, '/__tb_workspace/$ws/$rel');
    expect(RelayPathCodec.validate(raw!), isNull);

    final encoded = RelayPathCodec.encode(raw);
    expect(
      encoded,
      '/__tb_workspace/$ws/outputs/chat/unified_1/turn_2/'
      '%E9%93%B6%E5%B7%9D%20%E6%97%85%E8%A1%8C%25%E6%94%BB%E7%95%A5.docx',
    );
    // One pass only: encoding again would turn `%` into `%25`.
    expect(encoded, isNot(contains('+')));
    expect(encoded, isNot(contains('%25E9')));
    expect(RelayPathCodec.encode(encoded), isNot(encoded));

    // A leading slash on the relative part is normalised away; missing halves
    // cannot be addressed.
    expect(
      remoteWorkspaceVirtualPath(ws, '/outputs/x.docx'),
      '/__tb_workspace/$ws/outputs/x.docx',
    );
    expect(
      remoteWorkspaceVirtualPath(ws, r'outputs\chat\x.docx'),
      '/__tb_workspace/$ws/outputs/chat/x.docx',
    );
    expect(remoteWorkspaceVirtualPath('', rel), isNull);
    expect(remoteWorkspaceVirtualPath(ws, '  '), isNull);
  });

  test('legacy artifact without workspace_id is not downloadable; workspace '
      'items without a relative path are skipped for download', () {
    final onlyArtifacts = remoteAttachmentsFromToolResult(const {
      'tool_metadata': {
        'artifacts': [
          {'filename': '旧文件.pdf', 'path': r'C:\Users\me\旧文件.pdf', 'size_bytes': 10},
        ],
      },
    });
    expect(onlyArtifacts, hasLength(1));
    expect(onlyArtifacts.single.downloadable, isFalse);
    expect(onlyArtifacts.single.virtualPath, isNull);

    final items = remoteAttachmentsFromToolResult(const {
      'tool_metadata': {
        'workspace_items': [
          {
            'workspace_id': _wsId,
            'relative_path': _docxRel,
            'filename': _docxName,
            'size_bytes': 44686,
            'mime_type': _docxMime,
            'url': _itemUrl,
          },
          {
            'workspace_id': _wsId,
            'filename': '没有路径.txt',
            'size_bytes': 3,
          },
        ],
      },
    });
    expect(items, hasLength(2));
    expect(items[0].downloadable, isTrue);
    expect(items[1].downloadable, isFalse);
    expect(mergeRemoteAttachments(items, items), hasLength(2));
  });

  test('relative_path made only of slashes is not downloadable', () {
    final items = remoteAttachmentsFromToolResult(const {
      'tool_metadata': {
        'workspace_items': [
          {
            'workspace_id': _wsId,
            'relative_path': '////',
            'filename': '空白路径.docx',
            'size_bytes': 12,
          },
        ],
      },
    });
    expect(items, hasLength(1));
    final broken = items.single;
    expect(broken.workspaceId, _wsId);
    expect(broken.relativePath, '////');
    expect(broken.virtualPath, isNull);
    expect(broken.downloadable, isFalse);
  });

  test('progress and content arriving after a cancelled error keep the turn '
      'settled: streaming stays false and status stays cancelled', () async {
    final service = await readyService();
    addTearDown(service.dispose);

    socket.emit(
      _frame(seq: 1, turnId: 't_late', type: 'content', content: '前文'),
    );
    socket.emit(
      _frame(
        seq: 2,
        turnId: 't_late',
        type: 'error',
        content: 'Turn cancelled',
        metadata: const {
          'turn_terminal': true,
          'status': 'cancelled',
          'error_code': '',
          'retryable': false,
        },
      ),
    );
    await settle();

    final settled = service.messages.single;
    expect(settled.id, 'a:t_late');
    expect(settled.streaming, isFalse);
    expect(settled.status, RemoteTurnStatus.cancelled);

    // Late frames of the same turn still route into the bubble (the desktop
    // may flush its buffer after the abort), but must not reopen it.
    socket.emit(
      _frame(seq: 3, turnId: 't_late', type: 'progress', content: '迟到的进度'),
    );
    socket.emit(
      _frame(seq: 4, turnId: 't_late', type: 'content', content: '迟到正文'),
    );
    await settle();

    final late = service.messages.single;
    expect(late.streaming, isFalse);
    expect(late.status, RemoteTurnStatus.cancelled);
    expect(late.progress, contains('迟到的进度'));
    expect(late.text, startsWith('前文'));
  });

  test('same-name, same-size files in different folders of one turn are '
      'both kept', () async {
    final service = await readyService();
    addTearDown(service.dispose);

    const name = '报告.docx';
    const relA = 'outputs/chat/run_a/报告.docx';
    const relB = 'outputs/chat/run_b/报告.docx';

    Map<String, Object?> resultFrame(String callId, String rel, String url) =>
        <String, Object?>{
          'call_id': callId,
          'tool_name': 'exec',
          'tool_call_id': callId,
          'tool_metadata': {
            'workspace_items': [
              {
                'workspace_id': _wsId,
                'relative_path': rel,
                'filename': name,
                'size_bytes': 2048,
                'url': url,
              },
            ],
          },
        };

    socket.emit(
      _frame(
        seq: 1,
        turnId: 't_dup',
        type: 'tool_call',
        content: 'exec',
        metadata: const {'call_id': 'call_a', 'tool_name': 'exec'},
      ),
    );
    socket.emit(
      _frame(
        seq: 2,
        turnId: 't_dup',
        type: 'tool_result',
        content: 'OK',
        metadata: resultFrame('call_a', relA, 'u_a'),
      ),
    );
    socket.emit(
      _frame(
        seq: 3,
        turnId: 't_dup',
        type: 'tool_call',
        content: 'exec',
        metadata: const {'call_id': 'call_b', 'tool_name': 'exec'},
      ),
    );
    socket.emit(
      _frame(
        seq: 4,
        turnId: 't_dup',
        type: 'tool_result',
        content: 'OK',
        metadata: resultFrame('call_b', relB, 'u_b'),
      ),
    );
    await settle();

    final assistant = service.messages.single;
    expect(assistant.attachments, hasLength(2));
    expect(
      assistant.attachments.map((attachment) => attachment.relativePath),
      const [relA, relB],
    );
    expect(
      assistant.attachments.map((attachment) => attachment.filename),
      const [name, name],
    );
    expect(
      assistant.attachments.every((attachment) => attachment.downloadable),
      isTrue,
    );
  });

  test('orphan tool_result without a tool name or generated files creates '
      'no bubble', () async {
    final service = await readyService();
    addTearDown(service.dispose);

    // No prior tool_call, no `tool_name`, no `workspace_items`/`artifacts`.
    socket.emit(
      _frame(
        seq: 1,
        turnId: 't_orphan',
        type: 'tool_result',
        content: 'OK',
        metadata: const {'call_id': 'never-seen'},
      ),
    );
    await settle();
    expect(service.messages, isEmpty);

    // A later real event still opens the bubble, clean of any ghost tool row.
    socket.emit(
      _frame(seq: 2, turnId: 't_orphan', type: 'content', content: '正常正文'),
    );
    await settle();
    expect(service.messages, hasLength(1));
    final assistant = service.messages.single;
    expect(assistant.id, 'a:t_orphan');
    expect(assistant.text, '正常正文');
    expect(assistant.tools, isEmpty);
    expect(assistant.attachments, isEmpty);

    // A second orphan while the bubble exists must not add a tool row or a
    // new bubble either.
    socket.emit(
      _frame(
        seq: 3,
        turnId: 't_orphan',
        type: 'tool_result',
        content: 'still nothing',
        metadata: const {'call_id': 'also-unknown'},
      ),
    );
    await settle();
    expect(service.messages, hasLength(1));
    expect(service.messages.single.tools, isEmpty);
    expect(service.messages.single.text, '正常正文');
  });
}
