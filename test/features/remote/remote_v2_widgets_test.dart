import 'dart:async';
import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/database/remote_repository.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/remote/relay_connection.dart';
import 'package:Kelivo/core/services/remote/relay_socket.dart';
import 'package:Kelivo/core/services/remote/relay_token_client.dart';
import 'package:Kelivo/core/services/remote/remote_chat_message.dart';
import 'package:Kelivo/core/services/remote/remote_session_service.dart';
import 'package:Kelivo/core/services/remote/remote_ticket_store.dart';
import 'package:Kelivo/features/remote/controllers/remote_controller.dart';
import 'package:Kelivo/features/remote/pages/remote_chat_page.dart';
import 'package:Kelivo/features/remote/remote_conversation_store.dart';
import 'package:Kelivo/features/remote/widgets/remote_device_capsule.dart';
import 'package:Kelivo/features/remote/widgets/remote_device_palette.dart';
import 'package:Kelivo/features/remote/widgets/remote_status_strip.dart';
import 'package:Kelivo/shared/markdown/markdown_with_code_highlight.dart';
import 'package:Kelivo/icons/lucide_adapter.dart';
import 'package:Kelivo/l10n/app_localizations.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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

  void serverClose(int code, [String reason = '']) {
    if (!_closed.isCompleted) {
      _closed.complete(RelaySocketClose(code: code, reason: reason));
    }
  }

  void emit(String raw) {
    if (!_messages.isClosed) _messages.add(raw);
  }
}

const String _hello =
    '{"type":"relay.hello","pod":"relay-test-1","conn_id":"c-1",'
    '"server_time":1767579244}';

String _presence(bool online, {int ts = 1767579250}) =>
    jsonEncode(<String, Object?>{
      'type': 'relay.presence',
      'online': online,
      'pod': 'relay-test-1',
      'ts': ts,
    });

Future<void> _pumpFor(WidgetTester tester, [int frames = 16]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late RemoteRepository remoteRepository;
  late ChatDatabaseRepository chatRepository;
  late RemoteConversationStore store;
  late List<_FakeRelaySocket> sockets;
  late List<String> dialed;
  late RemoteSessionService session;
  late RemoteController controller;

  Future<void> setUpV2({SettingsProvider? settings}) async {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    remoteRepository = RemoteRepository(database);
    chatRepository = ChatDatabaseRepository(database);
    await chatRepository.ensureReady();
    store = RemoteConversationStore(repository: chatRepository);
    sockets = <_FakeRelaySocket>[];
    dialed = <String>[];
    await remoteRepository.upsertDesktop(
      deviceId: 'm_a',
      name: '书房电脑',
      platform: 'windows',
      pairedAt: DateTime(2026, 1, 1),
    );
    session = RemoteSessionService(
      repository: remoteRepository,
      ticketStore: RemoteTicketStore(store: InMemoryRelayKeyValueStore()),
      tokenClient: RelayTokenClient(baseUri: Uri.parse('http://127.0.0.1:1')),
      platformToken: () async => null,
      resolveTarget: (deviceId) async => RelayTarget(
        socketUri: Uri.parse('wss://relay.test/ws/phone?d=$deviceId'),
        accessToken: 'access-token',
      ),
      connector: (uri, {headers = const {}, protocols = const []}) async {
        dialed.add(uri.queryParameters['d']!);
        final socket = _FakeRelaySocket();
        sockets.add(socket);
        return socket;
      },
    );
    controller = RemoteController(
      session: session,
      repository: remoteRepository,
      conversations: store,
    );
    controller.start();
    addTearDown(controller.dispose);
    addTearDown(session.dispose);
  }

  Widget wrap(Widget child, {SettingsProvider? settings}) {
    final providers = <ChangeNotifierProvider>[
      ChangeNotifierProvider<RemoteController>.value(value: controller),
      if (settings != null)
        ChangeNotifierProvider<SettingsProvider>.value(value: settings),
    ];
    return MultiProvider(
      providers: providers,
      child: MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Center(child: child)),
      ),
    );
  }

  Future<void> dialAndHello(WidgetTester tester) async {
    sockets.last.emit(_hello);
    await _pumpFor(tester);
    expect(session.state, RemoteConnState.ready);
  }

  testWidgets('capsule shows device name and text status for every state', (
    tester,
  ) async {
    await setUpV2();
    await tester.pumpWidget(
      wrap(
        RemoteDeviceCapsule(
          deviceId: 'm_a',
          deviceName: '书房电脑',
          onTap: () {},
        ),
      ),
    );
    await _pumpFor(tester);

    // Idle without an error maps to "connecting".
    expect(find.text('书房电脑'), findsOneWidget);
    expect(find.text('连接中'), findsOneWidget);

    await session.connect('m_a');
    await _pumpFor(tester);
    await dialAndHello(tester);

    expect(find.text('在线'), findsOneWidget);
    expect(find.byType(RemoteStatusDot), findsOneWidget);
    final dot = tester.widget<RemoteStatusDot>(find.byType(RemoteStatusDot));
    expect(dot.color, const Color(0xFF22C55E));

    // Presence offline keeps the socket draining -> offline.
    sockets.last.emit(_presence(false));
    await _pumpFor(tester);
    expect(find.text('离线'), findsOneWidget);

    // 4004 -> failed with the error icon instead of a status dot.
    sockets.last.serverClose(4004, 'remote_disabled');
    await _pumpFor(tester);
    expect(find.text('连接失败'), findsOneWidget);
    expect(find.byIcon(Lucide.CircleAlert), findsOneWidget);
  });

  testWidgets('local capsule shows 本机对话 without a status dot', (
    tester,
  ) async {
    await setUpV2();
    await tester.pumpWidget(wrap(const RemoteDeviceCapsule()));
    await _pumpFor(tester);
    expect(find.text('本机对话'), findsOneWidget);
    expect(find.byType(RemoteStatusDot), findsNothing);
  });

  testWidgets('status strip collapses for local and online, explains and offers actions otherwise', (
    tester,
  ) async {
    await setUpV2();
    var retryTaps = 0;
    var localTaps = 0;

    Widget strip({String? deviceId = 'm_a'}) => wrap(
      RemoteStatusStrip(
        deviceId: deviceId,
        deviceName: deviceId == null ? null : '书房电脑',
        onRetry: () async => retryTaps++,
        onUseLocal: () async => localTaps++,
      ),
    );

    await tester.pumpWidget(strip());
    await _pumpFor(tester);
    // Idle without an error = connecting: words, no retry button.
    expect(find.text('正在连接 书房电脑…'), findsOneWidget);
    expect(find.text('重试连接'), findsNothing);

    await session.connect('m_a');
    await _pumpFor(tester);
    await dialAndHello(tester);
    // Online collapses to zero height.
    expect(find.byType(RemoteStatusStrip), findsOneWidget);
    expect(find.textContaining('正在连接'), findsNothing);
    expect(find.textContaining('已离线'), findsNothing);

    // Offline says the name, offers retry and use-this-phone.
    sockets.last.emit(_presence(false));
    await _pumpFor(tester);
    expect(find.text('书房电脑 已离线，重连后可继续发送'), findsOneWidget);
    expect(find.text('重试连接'), findsOneWidget);
    expect(find.text('改用本机'), findsOneWidget);
    await tester.tap(find.text('重试连接'));
    await _pumpFor(tester);
    expect(retryTaps, 1);
    await tester.tap(find.text('改用本机'));
    await _pumpFor(tester);
    expect(localTaps, 1);

    // 4004 = failed: includes the reason and retry, no use-local without callback.
    sockets.last.serverClose(4004, 'remote_disabled');
    await _pumpFor(tester);
    expect(find.text('连接失败：电脑未开启远程连接'), findsOneWidget);
    expect(find.text('重试连接'), findsOneWidget);
    expect(find.text('改用本机'), findsOneWidget);
  });

  testWidgets('status strip stays empty for a local conversation', (tester) async {
    await setUpV2();
    await tester.pumpWidget(wrap(const RemoteStatusStrip()));
    await _pumpFor(tester);
    expect(find.byType(RemoteStatusStrip), findsOneWidget);
    expect(find.textContaining('连接'), findsNothing);
    expect(find.textContaining('离线'), findsNothing);
  });

  testWidgets('remoteInputHintFor returns the state hint and null for local/online', (
    tester,
  ) async {
    await setUpV2();
    late AppLocalizations l10n;
    await tester.pumpWidget(
      wrap(Builder(builder: (context) {
        l10n = AppLocalizations.of(context)!;
        return const SizedBox.shrink();
      })),
    );
    await _pumpFor(tester);

    expect(remoteInputHintFor(l10n, RemoteViewState.local), isNull);
    expect(remoteInputHintFor(l10n, RemoteViewState.online), isNull);
    expect(
      remoteInputHintFor(l10n, RemoteViewState.connecting),
      '连接中，稍候即可发送',
    );
    expect(
      remoteInputHintFor(l10n, RemoteViewState.offline),
      '电脑离线，重连后可发送',
    );
    expect(
      remoteInputHintFor(l10n, RemoteViewState.reconnecting),
      '正在重连…',
    );
    expect(
      remoteInputHintFor(l10n, RemoteViewState.failed),
      '连接失败，请重试或改用本机',
    );
  });

  testWidgets(
    'chat page opened by conversation id renders stored system/user/assistant bubbles, '
    'device capsule and offline strip that disables sending',
    (tester) async {
      final harness = await createBusinessTestHarness();
      final settings = SettingsProvider(harness.preferences);
      await settings.loaded;
      await setUpV2();

      late Conversation conversation;
      // Drift transactions schedule through timers, which only tick while the
      // widget tester pumps; seed inside `runAsync` so the setup can await
      // them without a running frame loop.
      await tester.runAsync(() async {
        conversation = await store.createRemoteConversation(
          deviceId: 'm_a',
          deviceName: '书房电脑',
          platform: 'windows',
        );
        await store.appendUserMessage(conversation.id, '帮我整理资料');
        await store.appendAssistantMessage(
          conversationId: conversation.id,
          message: const RemoteChatMessage(
            id: 'a:t_0',
            fromUser: false,
            text: '已经帮你整理好了。',
            streaming: false,
            status: RemoteTurnStatus.completed,
          ),
          turnId: 't_0',
          deviceId: 'm_a',
        );
      });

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
            home: RemoteChatPage(conversationId: conversation.id),
          ),
        ),
      );
      // Let openConversation load the transcript and dial the desktop.
      await _pumpFor(tester, 30);
      expect(dialed, isNotEmpty);
      await dialAndHello(tester);

      // Stored transcript rendered: centered system notice + user + assistant.
      expect(find.text('已切换到电脑 书房电脑'), findsOneWidget);
      expect(find.text('帮我整理资料'), findsOneWidget);
      // The assistant answer goes through the markdown renderer, which paints
      // its own text run rather than a Text widget; assert what was handed to
      // it instead of scanning the widget tree.
      final markdown = tester.widget<MarkdownWithCodeHighlight>(
        find.byType(MarkdownWithCodeHighlight),
      );
      expect(markdown.text, '已经帮你整理好了。');

      // AppBar capsule shows the device name with the online text label.
      expect(find.byType(RemoteDeviceCapsule), findsOneWidget);
      expect(find.text('在线'), findsOneWidget);
      // Online: no status strip text, normal hint.
      expect(find.textContaining('已离线'), findsNothing);
      var textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.decoration?.hintText, '给电脑发消息');
      var sendButton = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Lucide.ArrowUp),
          matching: find.byType(IconButton),
        ),
      );
      expect(sendButton.onPressed, isNotNull);

      // Desktop goes offline: strip explains, hint changes, send is disabled,
      // and the draft already typed is kept.
      sockets.last.emit(_presence(false));
      await _pumpFor(tester);
      expect(find.text('书房电脑 已离线，重连后可继续发送'), findsOneWidget);
      expect(find.text('重试连接'), findsOneWidget);
      expect(find.text('改用本机'), findsOneWidget);
      textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.decoration?.hintText, '电脑离线，重连后可发送');
      sendButton = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Lucide.ArrowUp),
          matching: find.byType(IconButton),
        ),
      );
      expect(sendButton.onPressed, isNull);

      // Retry dials the desktop again. The widget tester's fake clock does
      // not finish `StreamSubscription.cancel()` inside the connection
      // teardown; one short real event-loop turn lets it complete before the
      // next frame pumps the new attempt.
      final before = dialed.length;
      await tester.tap(find.text('重试连接'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await _pumpFor(tester, 24);
      expect(dialed.length, greaterThan(before));
    },
  );
}
