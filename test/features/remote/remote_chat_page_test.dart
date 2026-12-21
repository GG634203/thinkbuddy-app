import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/features/remote/controllers/remote_controller.dart';
import 'package:Kelivo/features/remote/pages/remote_chat_page.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:markstream/markstream.dart';
import 'package:provider/provider.dart';

import '../../support/business_test_harness.dart';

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
    if (!_messages.isClosed) unawaited(_messages.close());
  }

  void emit(String raw) {
    if (!_messages.isClosed) _messages.add(raw);
  }
}

String _frame({
  required int seq,
  required String type,
  String turnId = 't_1',
  String content = '',
  Map<String, Object?> metadata = const <String, Object?>{},
}) => jsonEncode(<String, Object?>{
  'type': type,
  'seq': seq,
  'turn_id': turnId,
  'session_id': 's_1',
  if (content.isNotEmpty) 'content': content,
  'timestamp': 1767579244.812,
  'metadata': metadata,
  'protocol_version': '2.0',
});

Future<void> _pumpFor(WidgetTester tester, [int frames = 12]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  testWidgets('remote chat renders layered process, markdown, attachments', (
    tester,
  ) async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final repository = RemoteRepository(database);
    await repository.upsertDesktop(
      deviceId: 'm_desktop',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
    final desktop = (await repository.findDesktop('m_desktop'))!;
    final socket = _FakeRelaySocket();
    final service = RemoteSessionService(
      repository: repository,
      ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
      tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
      platformToken: () async => null,
      resolveTarget: (deviceId) async => RelayTarget(
        socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
        accessToken: 'access-token',
      ),
      connector: (uri, {headers = const {}, protocols = const []}) async =>
          socket,
    );
    addTearDown(service.dispose);
    final controller = RemoteController(session: service, repository: repository);
    addTearDown(controller.dispose);

    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<RemoteController>.value(value: controller),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: RemoteChatPage(desktop: desktop),
        ),
      ),
    );
    await _pumpFor(tester);
    socket.emit(
      '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1","server_time":1767579244}',
    );
    await _pumpFor(tester);

    await service.send('在桌面生成银川攻略');
    await _pumpFor(tester);

    for (final raw in <String>[
      _frame(
        seq: 1,
        type: 'progress',
        content: 'Query: 在桌面生成银川攻略',
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
      _frame(seq: 2, type: 'progress', content: 'Query: 在桌面生成银川攻略'),
      _frame(seq: 3, type: 'thinking', content: '先检索知识库。'),
      _frame(seq: 4, type: 'content', content: '## 银川攻略\n\n第一天：西夏王陵。'),
      _frame(
        seq: 5,
        type: 'tool_call',
        content: 'web_search',
        metadata: const {
          'args': {'query': '银川 冬季 旅游'},
          'call_id': 'call-1',
        },
      ),
      _frame(
        seq: 6,
        type: 'tool_result',
        content: '结果若干',
        metadata: const {
          'tool': 'web_search',
          'call_id': 'call-1',
          'tool_call_id': 'call-1',
          'tool_name': 'web_search',
          'tool_metadata': {'results': []},
        },
      ),
      _frame(
        seq: 7,
        type: 'tool_call',
        content: 'workspace_present',
        metadata: const {'args': {}, 'call_id': 'call-2'},
      ),
      _frame(
        seq: 8,
        type: 'tool_result',
        content: '已保存',
        metadata: const {
          'tool': 'workspace_present',
          'call_id': 'call-2',
          'tool_call_id': 'call-2',
          'tool_name': 'workspace_present',
          'tool_metadata': {
            'workspace_items': [
              {
                'workspace_id': 'ws_270fa4f1ffff5cfd938eb090972a208c',
                'relative_path':
                    'outputs/chat/u1/t1/银川旅行攻略_3天2晚_冬季版.docx',
                'filename': '银川旅行攻略_3天2晚_冬季版.docx',
                'mime_type':
                    'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
                'size_bytes': 44686,
                'url': '/files/workspace-items/ws_1/wsi_1?dt_workspace=',
              },
            ],
          },
        },
      ),
      _frame(seq: 9, type: 'reasoning_note', content: 'ignored'),
      _frame(
        seq: 10,
        type: 'done',
        metadata: const {'status': 'completed'},
      ),
    ]) {
      socket.emit(raw);
    }
    await _pumpFor(tester, 30);

    expect(tester.takeException(), isNull);
    // Process section collapsed by default: summary row, no thinking text.
    expect(find.textContaining('思考过程'), findsOneWidget);
    expect(find.textContaining('先检索知识库'), findsNothing);
    // Answer rendered, including the caret-free final text.
    // The answer goes through the app's Markdown renderer; paragraphs are
    // custom-painted, so assert on the source handed to it.
    final markdown = tester.widget<MarkstreamView>(
      find.byType(MarkstreamView),
    );
    expect(markdown.source, contains('第一天：西夏王陵'));
    // Attachment card with file name and size.
    expect(find.textContaining('银川旅行攻略_3天2晚_冬季版.docx'), findsOneWidget);
    expect(find.textContaining('43.6 KB'), findsOneWidget);

    // Expand the process section: thinking, progress, friendly tool names.
    await tester.tap(find.textContaining('思考过程'));
    await _pumpFor(tester);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('先检索知识库'), findsOneWidget);
    expect(find.textContaining('Query: 在桌面生成银川攻略'), findsOneWidget);
    expect(find.textContaining('联网搜索'), findsOneWidget);
    expect(find.textContaining('保存文件'), findsOneWidget);

    // Tap the download button: the ticket exchange cannot succeed in a widget
    // test (mocked HTTP), so the card must land on a readable failure state.
    await tester.tap(find.byTooltip('下载'));
    await _pumpFor(tester, 60);
    expect(tester.takeException(), isNull);
    expect(find.textContaining('下载失败'), findsOneWidget);

    // Leaving the page must not throw even with state in flight.
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpFor(tester, 20);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancelled turn shows the cancelled chip, not Turn cancelled', (
    tester,
  ) async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final repository = RemoteRepository(database);
    await repository.upsertDesktop(
      deviceId: 'm_desktop',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
    final desktop = (await repository.findDesktop('m_desktop'))!;
    final socket = _FakeRelaySocket();
    final service = RemoteSessionService(
      repository: repository,
      ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
      tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
      platformToken: () async => null,
      resolveTarget: (deviceId) async => RelayTarget(
        socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
        accessToken: 'access-token',
      ),
      connector: (uri, {headers = const {}, protocols = const []}) async =>
          socket,
    );
    addTearDown(service.dispose);
    final controller = RemoteController(session: service, repository: repository);
    addTearDown(controller.dispose);
    final harness = await createBusinessTestHarness();
    final settings = SettingsProvider(harness.preferences);
    await settings.loaded;

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsProvider>.value(value: settings),
          ChangeNotifierProvider<RemoteController>.value(value: controller),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: RemoteChatPage(desktop: desktop),
        ),
      ),
    );
    await _pumpFor(tester);
    socket.emit(
      '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1","server_time":1767579244}',
    );
    await _pumpFor(tester);
    await service.send('生成银川攻略');
    await _pumpFor(tester);
    socket.emit(
      _frame(
        seq: 1,
        type: 'progress',
        content: 'Query: 生成银川攻略',
        metadata: const {'call_kind': 'rag_retrieval'},
      ),
    );
    socket.emit(
      _frame(
        seq: 2,
        type: 'error',
        content: 'Turn cancelled',
        metadata: const {'turn_terminal': true, 'status': 'cancelled'},
      ),
    );
    socket.emit(
      _frame(
        seq: 3,
        type: 'done',
        metadata: const {'status': 'cancelled'},
      ),
    );
    await _pumpFor(tester, 30);

    expect(tester.takeException(), isNull);
    expect(find.text('已取消'), findsOneWidget);
    expect(find.textContaining('Turn cancelled'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await _pumpFor(tester, 10);
  });
}
