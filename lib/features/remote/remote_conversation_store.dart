import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../../core/database/chat_database_repository.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/conversation.dart';
import '../../core/models/message_part.dart';
import '../../core/services/remote/remote_chat_message.dart';

/// Binding metadata of a stored remote conversation.
class RemoteConversationInfo {
  const RemoteConversationInfo({
    required this.conversationId,
    required this.deviceId,
    required this.deviceName,
    this.platform = '',
  });

  final String conversationId;
  final String deviceId;
  final String deviceName;
  final String platform;
}

/// Reads and writes the locally stored transcript of a remote conversation
/// (v2 §4).
///
/// A remote conversation is an ordinary `conversations` row carrying
/// `extras['remote.deviceId']`; its messages are ordinary `message_rows` with
/// one extra `unknown` part (`kind='remote_process'`) for the folded process
/// layer. No schema change is involved: the local renderer never parses that
/// part, and the local model request path ignores conversations that carry the
/// remote binding.
class RemoteConversationStore {
  RemoteConversationStore({
    required ChatDatabaseRepository repository,
    Uuid? uuid,
  }) : _repository = repository,
       _uuid = uuid ?? const Uuid();

  final ChatDatabaseRepository _repository;
  final Uuid _uuid;

  static const String deviceIdKey = 'remote.deviceId';
  static const String deviceNameKey = 'remote.deviceName';
  static const String platformKey = 'remote.platform';
  static const String sessionIdKey = 'remote.sessionId';
  static const String turnIdKey = 'remote.turnId';

  static const String _titlePrefix = '与 ';
  static const String _titleSuffix = ' 的对话';
  static const String _fallbackTitle = '与电脑的对话';

  /// True when [conversation] is bound to a desktop instead of the phone.
  static bool isRemoteConversation(Conversation conversation) {
    final deviceId = conversation.extras[deviceIdKey];
    return deviceId is String && deviceId.isNotEmpty;
  }

  /// Device a conversation is bound to, or null for a local conversation.
  static String? deviceIdOf(Conversation conversation) {
    final deviceId = conversation.extras[deviceIdKey];
    return deviceId is String && deviceId.isNotEmpty ? deviceId : null;
  }

  /// Binding metadata for [conversationId], or null when it is not a stored
  /// remote conversation.
  Future<RemoteConversationInfo?> conversationInfo(String conversationId) async {
    final conversation = await _repository.getConversation(conversationId);
    if (conversation == null) return null;
    final deviceId = deviceIdOf(conversation);
    if (deviceId == null) return null;
    final name = conversation.extras[deviceNameKey];
    final platform = conversation.extras[platformKey];
    return RemoteConversationInfo(
      conversationId: conversation.id,
      deviceId: deviceId,
      deviceName: name is String && name.isNotEmpty ? name : '',
      platform: platform is String ? platform : '',
    );
  }

  Future<Conversation?> getConversation(String conversationId) =>
      _repository.getConversation(conversationId);

  /// Creates a new remote conversation and (optionally) the one-line system
  /// notice "已切换到电脑 {name}".
  Future<Conversation> createRemoteConversation({
    required String deviceId,
    required String deviceName,
    String platform = '',
    bool withSwitchMessage = true,
  }) async {
    final name = deviceName.trim();
    final conversation = Conversation(
      id: 'conv_remote_${_uuid.v4()}',
      title: _defaultTitle(name),
      assistantId: null,
      extras: <String, dynamic>{
        deviceIdKey: deviceId,
        deviceNameKey: name,
        if (platform.trim().isNotEmpty) platformKey: platform.trim(),
      },
    );
    await _repository.putConversation(conversation);
    if (withSwitchMessage) {
      await appendSystemMessage(
        conversation.id,
        '已切换到电脑 ${name.isEmpty ? '电脑' : name}',
      );
    }
    return await _repository.getConversation(conversation.id) ?? conversation;
  }

  Future<void> appendSystemMessage(String conversationId, String text) =>
      _append(
        conversationId,
        ChatMessage(
          id: 'rs_${_uuid.v4()}',
          role: 'system',
          parts: <MessagePart>[TextPart(text)],
          conversationId: conversationId,
        ),
      );

  /// Persists one user message. Promotes the placeholder conversation title
  /// to the first message's text when it is still the default.
  Future<void> appendUserMessage(
    String conversationId,
    String text, {
    bool promoteTitle = true,
  }) async {
    await _append(
      conversationId,
      ChatMessage(
        id: 'ru_${_uuid.v4()}',
        role: 'user',
        parts: <MessagePart>[TextPart(text)],
        conversationId: conversationId,
      ),
    );
    if (!promoteTitle) return;
    try {
      final conversation = await _repository.getConversation(conversationId);
      if (conversation == null) return;
      final isPlaceholderTitle =
          (conversation.title.startsWith(_titlePrefix) &&
              conversation.title.endsWith(_titleSuffix)) ||
          conversation.title == _fallbackTitle;
      if (!isPlaceholderTitle) return;
      final compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (compact.isEmpty) return;
      final title = compact.length <= 30 ? compact : '${compact.substring(0, 29)}…';
      await _repository.putConversation(conversation.copyWith(title: title));
    } on Object {
      // Title promotion is cosmetic; the message is already stored.
    }
  }

  /// Persists the assistant answer and its folded process layer once.
  Future<void> appendAssistantMessage({
    required String conversationId,
    required RemoteChatMessage message,
    required String turnId,
    required String deviceId,
  }) async {
    final parts = <MessagePart>[
      TextPart(message.text),
      UnknownPart(
        rawKind: remoteProcessPartKind,
        payload: jsonEncode(
          remoteProcessToJson(message, turnId: turnId, deviceId: deviceId),
        ),
      ),
    ];
    await _append(
      conversationId,
      ChatMessage(
        id: 'ra_${_uuid.v4()}',
        role: 'assistant',
        parts: parts,
        conversationId: conversationId,
      ),
    );
  }

  /// Loads the transcript (system + user + assistant bubbles, in order).
  Future<List<RemoteChatMessage>> loadTranscript(String conversationId) async {
    final out = <RemoteChatMessage>[];
    const pageSize = 500;
    var start = 0;
    while (true) {
      final rows = await _repository.getMessagesRange(
        conversationId,
        start: start,
        limit: pageSize,
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        out.add(_toBubble(row));
      }
      if (rows.length < pageSize) break;
      start += rows.length;
    }
    return out;
  }

  RemoteChatMessage _toBubble(ChatMessage row) {
    switch (row.role) {
      case 'system':
        return RemoteChatMessage(
          id: 'sys:${row.id}',
          fromUser: false,
          isSystem: true,
          text: row.content,
          status: RemoteTurnStatus.completed,
        );
      case 'user':
        return RemoteChatMessage(
          id: 'uh:${row.id}',
          fromUser: true,
          text: row.content,
          status: RemoteTurnStatus.completed,
        );
      default:
        Object? process;
        for (final part in row.parts) {
          if (part is UnknownPart && part.rawKind == remoteProcessPartKind) {
            try {
              process = jsonDecode(part.payload);
            } on FormatException {
              process = null;
            }
            break;
          }
        }
        return remoteMessageFromProcessJson(
          id: 'ah:${row.id}',
          text: row.content,
          raw: process,
        );
    }
  }

  /// Stores the desktop session id (and optionally the open turn id) in the
  /// conversation's extras.
  Future<void> updateCursor(
    String conversationId, {
    String? sessionId,
    String? turnId,
  }) async {
    if (sessionId != null && sessionId.isEmpty && turnId == null) return;
    try {
      await _repository.updateConversationExtras(conversationId, (current) {
        if (sessionId != null && sessionId.isNotEmpty) {
          current[sessionIdKey] = sessionId;
        }
        if (turnId != null && turnId.isNotEmpty) {
          current[turnIdKey] = turnId;
        }
        return current;
      });
    } on StateError {
      // Conversation was deleted while a turn was running.
    }
  }

  /// Removes the unfinished-turn marker after `done`.
  Future<void> clearTurn(String conversationId) async {
    try {
      await _repository.updateConversationExtras(conversationId, (current) {
        current.remove(turnIdKey);
        return current;
      });
    } on StateError {
      // Conversation was deleted while a turn was running.
    }
  }

  Future<void> _append(String conversationId, ChatMessage message) async {
    final conversation = await _repository.getConversation(conversationId);
    if (conversation == null) return;
    await _repository.appendLinearMessageToConversation(
      conversation: conversation,
      message: message,
      selectVersion: false,
      touchUpdatedAt: true,
    );
  }

  static String _defaultTitle(String deviceName) => deviceName.isEmpty
      ? _fallbackTitle
      : '$_titlePrefix$deviceName$_titleSuffix';
}
