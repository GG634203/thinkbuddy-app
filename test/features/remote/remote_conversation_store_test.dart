import 'dart:convert';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/chat_database_repository.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/services/remote/remote_chat_message.dart';
import 'package:Kelivo/features/remote/remote_conversation_store.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  late ChatDatabaseRepository repository;
  late RemoteConversationStore store;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    await repository.ensureReady();
    store = RemoteConversationStore(repository: repository);
  });

  tearDown(() async {
    await repository.close();
  });

  test('creates a remote conversation with the switch notice and binding extras', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
      platform: 'windows',
    );

    expect(conversation.id, startsWith('conv_remote_'));
    expect(conversation.title, '与 书房电脑 的对话');
    expect(conversation.assistantId, isNull);
    expect(RemoteConversationStore.isRemoteConversation(conversation), isTrue);
    expect(RemoteConversationStore.deviceIdOf(conversation), 'm_a');
    expect(conversation.extras[RemoteConversationStore.deviceNameKey], '书房电脑');
    expect(conversation.extras[RemoteConversationStore.platformKey], 'windows');

    final info = await store.conversationInfo(conversation.id);
    expect(info, isNotNull);
    expect(info!.deviceId, 'm_a');
    expect(info.deviceName, '书房电脑');
    expect(info.platform, 'windows');

    final transcript = await store.loadTranscript(conversation.id);
    expect(transcript, hasLength(1));
    expect(transcript.single.isSystem, isTrue);
    expect(transcript.single.fromUser, isFalse);
    expect(transcript.single.text, '已切换到电脑 书房电脑');
  });

  test('empty device name uses the fallback title and switch notice', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '  ',
    );
    expect(conversation.title, '与电脑的对话');
    final transcript = await store.loadTranscript(conversation.id);
    expect(transcript.single.text, '已切换到电脑 电脑');
  });

  test('withSwitchMessage false stores no system message', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
      withSwitchMessage: false,
    );
    expect(await store.loadTranscript(conversation.id), isEmpty);
  });

  test('local conversations are not remote and have no info', () async {
    final local = Conversation(id: 'local-1', title: '本机对话');
    await repository.putConversation(local);
    expect(RemoteConversationStore.isRemoteConversation(local), isFalse);
    expect(RemoteConversationStore.deviceIdOf(local), isNull);
    expect(await store.conversationInfo('local-1'), isNull);
    expect(await store.conversationInfo('missing'), isNull);
  });

  test('appendUserMessage promotes the placeholder title and keeps order', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
    );

    await store.appendUserMessage(conversation.id, '帮我  整理\n这份文档');
    final afterShort = await repository.getConversation(conversation.id);
    expect(afterShort!.title, '帮我 整理 这份文档');

    // A second message never overrides the promoted title.
    await store.appendUserMessage(conversation.id, '第二条');
    final afterSecond = await repository.getConversation(conversation.id);
    expect(afterSecond!.title, '帮我 整理 这份文档');

    final transcript = await store.loadTranscript(conversation.id);
    expect(transcript.map((m) => m.text).toList(), <String>[
      '已切换到电脑 书房电脑',
      '帮我  整理\n这份文档',
      '第二条',
    ]);
    expect(transcript[1].fromUser, isTrue);
    expect(transcript[1].isSystem, isFalse);
    expect(transcript[1].id, startsWith('uh:'));
    expect(transcript[0].id, startsWith('sys:'));
  });

  test('long first user message is truncated in the promoted title', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '',
    );
    final long = '这是一条非常非常非常非常非常非常非常非常非常非常长的第一条消息';
    await store.appendUserMessage(conversation.id, long);
    final updated = await repository.getConversation(conversation.id);
    expect(updated!.title.length, 30);
    expect(updated.title.endsWith('…'), isTrue);
    expect(updated.title.startsWith('这是一条非常'), isTrue);
  });

  test('promoteTitle false leaves the placeholder title untouched', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
    );
    await store.appendUserMessage(
      conversation.id,
      '不会改标题',
      promoteTitle: false,
    );
    final updated = await repository.getConversation(conversation.id);
    expect(updated!.title, '与 书房电脑 的对话');
  });

  test('assistant message round-trips text and the folded process part', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
      withSwitchMessage: false,
    );
    final assistant = RemoteChatMessage(
      id: 'a:t_1',
      fromUser: false,
      text: '## 答案\n\n完成。',
      streaming: false,
      thinking: '先想一想',
      progress: const <String>['检索知识库', '读取文件'],
      tools: const <RemoteToolCall>[
        RemoteToolCall(
          id: 'call-1',
          name: 'web_search',
          summary: '银川攻略',
          done: true,
          resultSummary: '3 条结果',
        ),
      ],
      attachments: const <RemoteChatAttachment>[
        RemoteChatAttachment(
          filename: '攻略.docx',
          workspaceId: 'ws_1',
          relativePath: 'outputs/攻略.docx',
          sizeBytes: 2048,
          mimeType: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          title: '银川攻略',
          caption: '生成的文件',
          url: '/files/workspace-items/ws_1/doc',
        ),
      ],
      status: RemoteTurnStatus.completed,
      phase: RemoteTurnPhase.writing,
    );

    await store.appendAssistantMessage(
      conversationId: conversation.id,
      message: assistant,
      turnId: 't_1',
      deviceId: 'm_a',
    );

    // The stored row carries the plain answer plus one unknown remote_process part.
    final rows = await repository.getMessagesRange(conversation.id, start: 0, limit: 10);
    expect(rows, hasLength(1));
    expect(rows.single.role, 'assistant');
    expect(rows.single.content, '## 答案\n\n完成。');
    final remoteParts = rows.single.parts
        .whereType<UnknownPart>()
        .where((p) => p.rawKind == remoteProcessPartKind)
        .toList();
    expect(remoteParts, hasLength(1));
    final decoded = jsonDecode(remoteParts.single.payload) as Map<String, dynamic>;
    expect(decoded['v'], 1);
    expect(decoded['turnId'], 't_1');
    expect(decoded['deviceId'], 'm_a');

    final transcript = await store.loadTranscript(conversation.id);
    expect(transcript, hasLength(1));
    final bubble = transcript.single;
    expect(bubble.fromUser, isFalse);
    expect(bubble.isSystem, isFalse);
    expect(bubble.id, startsWith('ah:'));
    expect(bubble.text, '## 答案\n\n完成。');
    expect(bubble.thinking, '先想一想');
    expect(bubble.progress, <String>['检索知识库', '读取文件']);
    expect(bubble.tools, hasLength(1));
    expect(bubble.tools.single.id, 'call-1');
    expect(bubble.tools.single.name, 'web_search');
    expect(bubble.tools.single.summary, '银川攻略');
    expect(bubble.tools.single.done, isTrue);
    expect(bubble.tools.single.resultSummary, '3 条结果');
    expect(bubble.attachments, hasLength(1));
    final attachment = bubble.attachments.single;
    expect(attachment.filename, '攻略.docx');
    expect(attachment.workspaceId, 'ws_1');
    expect(attachment.relativePath, 'outputs/攻略.docx');
    expect(attachment.sizeBytes, 2048);
    expect(attachment.title, '银川攻略');
    expect(attachment.caption, '生成的文件');
    expect(attachment.url, '/files/workspace-items/ws_1/doc');
    expect(bubble.status, RemoteTurnStatus.completed);
    expect(bubble.phase, RemoteTurnPhase.writing);
  });

  test('corrupt process json degrades to the plain answer', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
      withSwitchMessage: false,
    );
    await repository.appendLinearMessageToConversation(
      conversation: conversation,
      message: ChatMessage(
        id: 'a_bad',
        role: 'assistant',
        conversationId: conversation.id,
        parts: const <MessagePart>[
          TextPart('仍然可读的答案'),
          UnknownPart(rawKind: remoteProcessPartKind, payload: '{broken'),
        ],
      ),
    );
    final transcript = await store.loadTranscript(conversation.id);
    expect(transcript.single.text, '仍然可读的答案');
    expect(transcript.single.thinking, isEmpty);
    expect(transcript.single.status, RemoteTurnStatus.completed);
  });

  test('updateCursor stores session and turn, clearTurn removes only the turn', () async {
    final conversation = await store.createRemoteConversation(
      deviceId: 'm_a',
      deviceName: '书房电脑',
      withSwitchMessage: false,
    );

    await store.updateCursor(
      conversation.id,
      sessionId: 's_1',
      turnId: 't_1',
    );
    var fresh = await repository.getConversation(conversation.id);
    expect(fresh!.extras[RemoteConversationStore.sessionIdKey], 's_1');
    expect(fresh.extras[RemoteConversationStore.turnIdKey], 't_1');

    await store.clearTurn(conversation.id);
    fresh = await repository.getConversation(conversation.id);
    expect(fresh!.extras[RemoteConversationStore.sessionIdKey], 's_1');
    expect(fresh.extras.containsKey(RemoteConversationStore.turnIdKey), isFalse);

    // Empty values are ignored; clearing a deleted conversation does not throw.
    await store.updateCursor(conversation.id, sessionId: '');
    fresh = await repository.getConversation(conversation.id);
    expect(fresh!.extras[RemoteConversationStore.sessionIdKey], 's_1');
    await store.updateCursor('missing', sessionId: 's_x');
    await store.clearTurn('missing');
    await store.appendUserMessage('missing', '不会有行');
    await store.appendSystemMessage('missing', '不会有行');
  });
}
