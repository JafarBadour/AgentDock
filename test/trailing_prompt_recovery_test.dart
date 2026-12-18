// Reconnecting to an agent re-sent an old message. The transcript ending on a
// user bubble was read as "that send never left the phone", but a turn the
// user stopped — and one that ended before the agent said anything — ends the
// same way. Those were delivered, so every reconnect prompted the agent again
// with a message from days ago.
import 'dart:async';
import 'dart:io';

import 'package:agentplantation/data/local/app_database.dart';
import 'package:agentplantation/data/models/agent_mode.dart';
import 'package:agentplantation/data/models/agent_model.dart';
import 'package:agentplantation/data/models/agent_provider.dart';
import 'package:agentplantation/data/models/chat.dart';
import 'package:agentplantation/data/models/chat_message.dart';
import 'package:agentplantation/data/models/host.dart';
import 'package:agentplantation/data/models/prompt_image.dart';
import 'package:agentplantation/data/models/repo.dart';
import 'package:agentplantation/services/agent_session.dart';
import 'package:agentplantation/services/chat_session_runtime.dart';
import 'package:agentplantation/services/cursor_acp_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingSession implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();
  final List<String> prompts = [];

  void emit(AcpUpdate update) => _updates.add(update);

  @override
  Stream<AcpUpdate> get updates => _updates.stream;

  @override
  String? get sessionId => 'test';

  @override
  AcpTransport get transport => AcpTransport.durable;

  @override
  AgentSessionMode mode = AgentSessionMode.agent;

  @override
  PermissionPolicy permissionPolicy = PermissionPolicy.ask;

  @override
  List<AgentModel> get availableModels => const [];

  @override
  String? get currentModelId => null;

  @override
  List<String> get availableModeIds => const [];

  @override
  AcpAgentCapabilities get capabilities =>
      const AcpAgentCapabilities(loadSession: true);

  @override
  bool get isPromptActive => false;

  @override
  bool get resumedInPlace => true;

  @override
  void seedModelCatalog(List<AgentModel> models) {}

  @override
  Future<void> prompt(
    String text, {
    List<PromptImage> images = const [],
    String? userMessageId,
    DateTime? userCreatedAt,
    bool force = false,
  }) async {
    prompts.add(text);
  }

  @override
  Future<void> cancel() async {}

  @override
  Future<void> setMode(AgentSessionMode next) async => mode = next;

  @override
  Future<void> setModel(String modelId) async {}

  @override
  void setPermissionPolicy(PermissionPolicy policy) {
    permissionPolicy = policy;
  }

  @override
  void resolvePermission(Object requestId, String optionId) {}

  @override
  void cancelOpenPermissions() {}

  @override
  Future<void> ensureModelCatalog({
    required List<Map<String, dynamic>> mcpServers,
  }) async {}

  @override
  void handOffPrompt() {}

  @override
  Future<void> close() => _updates.close();
}

Future<AppDatabase> _dbWithChat() async {
  final db = AppDatabase(overridePath: inMemoryDatabasePath);
  final now = DateTime.utc(2026);
  await db.upsertHost(
    Host(
      id: 'host',
      alias: 'host',
      hostname: 'example.com',
      username: 'test',
      createdAt: now,
    ),
  );
  await db.upsertRepo(
    Repo(
      id: 'repo',
      hostId: 'host',
      name: 'repo',
      remotePath: '/repo',
      createdAt: now,
    ),
  );
  await db.upsertChat(
    Chat(
      id: 'chat',
      repoId: 'repo',
      title: 'chat',
      provider: AgentProvider.claude,
      createdAt: now,
      updatedAt: now,
    ),
  );
  return db;
}

/// A chat whose transcript ends on a user bubble the agent never answered.
Future<ChatMessage> _trailingUserMessage(
  AppDatabase db, {
  required Duration age,
  String id = 'user-1',
  String content = 'no stop',
}) async {
  final sentAt = DateTime.now().subtract(age);
  await db.insertMessage(
    ChatMessage(
      id: 'assistant-0',
      chatId: 'chat',
      role: MessageRole.assistant,
      content: 'earlier reply',
      createdAt: sentAt.subtract(const Duration(minutes: 1)),
    ),
  );
  final message = ChatMessage(
    id: id,
    chatId: 'chat',
    role: MessageRole.user,
    content: content,
    createdAt: sentAt,
  );
  await db.insertMessage(message);
  return message;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // The prompt path resolves image attachments against the documents dir.
    final tmp = Directory.systemTemp.createTempSync('trailing-recovery-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
  });

  test('a stopped turn is not prompted again on reconnect', () async {
    final db = await _dbWithChat();
    final sent = await _trailingUserMessage(db, age: const Duration(hours: 1));
    // The host took this one; the user then hit Stop, so nothing answered it.
    await db.appendDeliveredUserId('chat', sent.id);

    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );
    await runtime.syncTranscriptFromDb();

    await runtime.recoverTrailingUserPromptIfStuck();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(session.prompts, isEmpty);
    expect(runtime.outboundQueue, isEmpty);
    expect(runtime.deliveryError, isNull);
    expect(
      runtime.entries.any((e) => e.messageId == sent.id),
      isTrue,
      reason: 'the bubble stays where the user left it',
    );

    await runtime.disposeRuntime();
  });

  test('a send that never reached the host is still redelivered', () async {
    final db = await _dbWithChat();
    final sent = await _trailingUserMessage(
      db,
      age: const Duration(minutes: 5),
      content: 'did u finish?',
    );

    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );
    await runtime.syncTranscriptFromDb();

    await runtime.recoverTrailingUserPromptIfStuck();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(session.prompts, ['did u finish?']);
    expect(runtime.outboundQueue, isEmpty, reason: 'drained, not parked');
    expect(
      await db.getDeliveredUserIds('chat'),
      contains(sent.id),
      reason: 'delivery is recorded so the next reconnect stands down',
    );

    await runtime.disposeRuntime();
  });

  test(
    'recovery is dropped once the bubble is older than the window',
    () async {
      final db = await _dbWithChat();
      await _trailingUserMessage(db, age: const Duration(days: 3));

      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.syncTranscriptFromDb();

      await runtime.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(
        session.prompts,
        isEmpty,
        reason: 'three days on, this is history rather than a lost send',
      );
      expect(runtime.outboundQueue, isEmpty);

      await runtime.disposeRuntime();
    },
  );

  test('a bubble painted seconds ago is left to the send in flight', () async {
    final db = await _dbWithChat();
    await _trailingUserMessage(db, age: const Duration(seconds: 2));

    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );
    await runtime.syncTranscriptFromDb();

    await runtime.recoverTrailingUserPromptIfStuck();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(session.prompts, isEmpty);

    await runtime.disposeRuntime();
  });

  test('delivering a prompt records it against the chat', () async {
    final db = await _dbWithChat();
    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );

    await runtime.enqueueOrPrompt('build the apk');
    await Future<void>.delayed(const Duration(milliseconds: 200));

    expect(session.prompts, ['build the apk']);
    final delivered = (await db.getDeliveredUserIds('chat')).lastOrNull;
    expect(delivered, isNotNull);
    expect(
      runtime.entries.any((e) => e.messageId == delivered),
      isTrue,
      reason: 'the marker names the bubble that was sent',
    );

    await runtime.disposeRuntime();
  });

  test(
    'a message confirmed before the app restarted is not sent again',
    () async {
      // The in-memory list of confirmed ids dies with the runtime, so the first
      // connect after the app was killed still sent the message. ADSM refused to
      // answer it twice, but the send is what we are stopping here.
      final db = await _dbWithChat();
      final sent = await _trailingUserMessage(
        db,
        age: const Duration(hours: 1),
      );

      final first = _RecordingSession();
      final before = ChatSessionRuntime(chatId: 'chat', session: first, db: db);
      before.startListening();
      first.emit(AcpUpdate.promptAccepted(sent.id));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await before.disposeRuntime();

      // A fresh runtime — nothing in memory, exactly as after a cold start.
      final second = _RecordingSession();
      final after = ChatSessionRuntime(chatId: 'chat', session: second, db: db);
      await after.syncTranscriptFromDb();

      await after.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(second.prompts, isEmpty, reason: 'the host already took it');
      expect(after.outboundQueue, isEmpty);

      await after.disposeRuntime();
    },
  );

  test('the host refusing a repeat is remembered across runs', () async {
    // How a message delivered before any of this shipped stops being offered:
    // it is sent once, refused, and recorded — never sent a third time.
    final db = await _dbWithChat();
    final sent = await _trailingUserMessage(db, age: const Duration(hours: 2));

    final first = _RecordingSession();
    final before = ChatSessionRuntime(chatId: 'chat', session: first, db: db);
    before.startListening();
    first.emit(AcpUpdate.promptDuplicate(sent.id));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await db.getDeliveredUserIds('chat'), contains(sent.id));
    await before.disposeRuntime();

    final second = _RecordingSession();
    final after = ChatSessionRuntime(chatId: 'chat', session: second, db: db);
    await after.syncTranscriptFromDb();

    await after.recoverTrailingUserPromptIfStuck();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(second.prompts, isEmpty);

    await after.disposeRuntime();
  });

  test('an unrelated chat update does not wipe the marker', () async {
    // upsertChat replaces the row; a stale Chat snapshot must not clear it.
    final db = await _dbWithChat();
    await db.appendDeliveredUserId('chat', 'user-1');
    final chat = await db.getChat('chat');
    await db.upsertChat(chat!);

    expect(await db.getDeliveredUserIds('chat'), contains('user-1'));
  });
}
