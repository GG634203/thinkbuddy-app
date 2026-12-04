import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:Kelivo/core/models/conversation.dart';
import 'package:Kelivo/core/models/persona_binding.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/core/services/persona/persona_service.dart';
import 'package:Kelivo/features/home/services/message_builder_service.dart';

class _Chats extends ChatService {
  Conversation? selected;

  @override
  Conversation? getConversation(String id) =>
      selected?.id == id ? selected : null;
}

class _FileBundle extends CachingAssetBundle {
  _FileBundle(this.value);

  final String value;

  @override
  Future<ByteData> load(String key) async {
    if (key != PersonaService.assetPath) {
      throw FlutterError('unexpected asset $key');
    }
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(value)));
  }
}

void main() {
  late BuildContext context;

  Future<void> pumpCatalog(WidgetTester tester) async {
    final service = PersonaService(
      bundle: _FileBundle(
        File('assets/personas/personas.json').readAsStringSync(),
      ),
    );
    await tester.runAsync(service.load);
    await tester.pumpWidget(
      ChangeNotifierProvider<PersonaService>.value(
        value: service,
        child: Builder(
          builder: (value) {
            context = value;
            return const SizedBox();
          },
        ),
      ),
    );
  }

  testWidgets(
    'a selected persona is appended inside the system message after the prompt',
    (tester) async {
      await pumpCatalog(tester);
      final builder = MessageBuilderService(
        chatService: _Chats(),
        contextProvider: context,
      );
      final conversation = Conversation(
        id: 'c',
        title: 'C',
        extras: const PersonaBinding(slug: 'teacher').applyTo(const {}),
      );
      final messages = <Map<String, dynamic>>[
        {'role': 'system', 'content': 'You are the assistant.'},
        {'role': 'user', 'content': 'Hi'},
      ];

      await builder.injectPersonaPrompt(messages, conversation: conversation);

      expect(messages, hasLength(2));
      expect(messages.first['role'], 'system');
      final system = messages.first['content'] as String;
      expect(system, startsWith('You are the assistant.'));
      expect(system, contains('<persona name="老师" slug="teacher">'));
      expect(system, contains('</persona>'));
      expect(
        system.indexOf('<persona name='),
        greaterThan(system.indexOf('You are the assistant.')),
      );
      expect(messages.last, {'role': 'user', 'content': 'Hi'});
    },
  );

  testWidgets('the persona is injected even without an assistant prompt', (
    tester,
  ) async {
    await pumpCatalog(tester);
    final builder = MessageBuilderService(
      chatService: _Chats(),
      contextProvider: context,
    );
    final conversation = Conversation(
      id: 'c',
      title: 'C',
      extras: const PersonaBinding(slug: 'teacher').applyTo(const {}),
    );
    final messages = <Map<String, dynamic>>[
      {'role': 'user', 'content': 'Hi'},
    ];

    await builder.injectPersonaPrompt(messages, conversation: conversation);

    expect(messages.first['role'], 'system');
    expect(messages.first['content'], contains('<persona name="老师"'));
  });

  testWidgets('without a selection the request body is unchanged', (
    tester,
  ) async {
    await pumpCatalog(tester);
    final builder = MessageBuilderService(
      chatService: _Chats(),
      contextProvider: context,
    );
    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': 'You are the assistant.'},
      {'role': 'user', 'content': 'Hi'},
    ];
    final before = jsonEncode(messages);

    await builder.injectPersonaPrompt(
      messages,
      conversation: Conversation(id: 'c', title: 'C'),
    );

    expect(jsonEncode(messages), before);
  });

  testWidgets('a stale slug is skipped without touching the request', (
    tester,
  ) async {
    await pumpCatalog(tester);
    final builder = MessageBuilderService(
      chatService: _Chats(),
      contextProvider: context,
    );
    final messages = <Map<String, dynamic>>[
      {'role': 'system', 'content': 'You are the assistant.'},
      {'role': 'user', 'content': 'Hi'},
    ];
    final before = jsonEncode(messages);

    await builder.injectPersonaPrompt(
      messages,
      conversation: Conversation(
        id: 'c',
        title: 'C',
        extras: const {PersonaBinding.keySlug: 'not-exist'},
      ),
    );

    expect(jsonEncode(messages), before);
  });
}
