// A chat that keeps a resume id the agent no longer holds accepts messages and
// answers none of them. The Claude adapter does not say "session not found"
// for that — it reports a missing *resource* and names the session only in the
// error payload, so the matcher walked straight past it.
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
import 'package:agentplantation/services/ssh_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Verbatim from the banner: the adapter's reply to a prompt on a resume id it
/// has forgotten.
const _resourceNotFound =
    "{'code': -32002, 'message': 'Resource not found', "
    "'data': {'sessionId': 'f0c0e7b1-0b1a-4d6b-9a6e-2b7c1f0a9d33'}}";

class _Session implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();
  final List<String> prompts = [];
  final List<bool> forced = [];

  void emit(AcpUpdate update) => _updates.add(update);

  @override
  Stream<AcpUpdate> get updates => _updates.stream;
  @override
  String? get sessionId => 'gone';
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
    forced.add(force);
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
      acpSessionId: 'f0c0e7b1-0b1a-4d6b-9a6e-2b7c1f0a9d33',
      createdAt: now,
      updatedAt: now,
    ),
  );
  return db;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // The prompt path resolves image attachments against the documents dir.
    final tmp = Directory.systemTemp.createTempSync('session-gone-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
  });

  group('a resume id the agent no longer holds', () {
    test('is recognised from the adapter\'s own wording', () {
      expect(isAcpSessionGoneText(_resourceNotFound), isTrue);
      // The older wordings still count.
      expect(isAcpSessionGoneText('Session not found'), isTrue);
      expect(
        isAcpSessionGoneText("{'code': -32603, 'message': 'session gone'}"),
        isTrue,
      );
      // A missing resource that is not a session is somebody else's problem.
      expect(
        isAcpSessionGoneText(
          "{'code': -32002, 'message': 'Resource not found', "
          "'data': {'uri': 'file:///tmp/x'}}",
        ),
        isFalse,
      );
    });

    test('is dropped so the next connect starts a fresh session', () async {
      final db = await _dbWithChat();
      final session = _Session();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();

      session.emit(const AcpUpdate.error(_resourceNotFound));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect((await db.getChat('chat'))?.acpSessionId, isNull);
      await runtime.disposeRuntime();
    });

    test('hands back the message no agent ever saw', () async {
      // The host marks a prompt id as run before it forwards the prompt, so
      // both sides call this delivered while nothing ran it.
      final db = await _dbWithChat();
      final session = _Session();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      final asked = ChatMessage(
        id: 'm-1',
        chatId: 'chat',
        role: MessageRole.user,
        content: 'what env vars do we need?',
        createdAt: DateTime.now(),
      );
      await runtime.appendUserMessage(asked);
      await db.setDeliveredUserIds('chat', ['m-1']);
      await runtime.restoreDeliveredUserIds();

      session.emit(const AcpUpdate.error(_resourceNotFound));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(
        runtime.outboundQueue.map((m) => m.id),
        ['m-1'],
        reason: 'it is owed an answer, so it goes back on the queue',
      );
      expect(
        await db.getDeliveredUserIds('chat'),
        isEmpty,
        reason: 'delivered to a session that does not exist is not delivered',
      );

      await runtime.disposeRuntime();
    });

    test('hands back several in the order they were written', () async {
      final db = await _dbWithChat();
      final session = _Session();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      final t0 = DateTime.now().subtract(const Duration(minutes: 1));
      for (final (i, text) in ['first', 'second'].indexed) {
        await runtime.appendUserMessage(
          ChatMessage(
            id: 'm-$i',
            chatId: 'chat',
            role: MessageRole.user,
            content: text,
            createdAt: t0.add(Duration(seconds: i)),
          ),
        );
      }

      session.emit(const AcpUpdate.error(_resourceNotFound));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(runtime.outboundQueue.map((m) => m.content), ['first', 'second']);
      await runtime.disposeRuntime();
    });

    test('re-sends it on the fresh session, forced', () async {
      // Both guards that would normally stop a re-send are wrong here: the
      // host transcript has the message (it is written before the prompt is
      // forwarded) and the host's repeat guard has its id. Neither means it
      // ran. The re-send has to go out, and has to go out with `force`.
      final db = await _dbWithChat();
      final dead = _Session();
      final fresh = _Session();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: dead,
        db: db,
        sessionFactory: () async => fresh,
      )..hostMessageIdsProbe = () async => {'m-1'};
      runtime.startListening();
      await runtime.appendUserMessage(
        ChatMessage(
          id: 'm-1',
          chatId: 'chat',
          role: MessageRole.user,
          content: 'what env vars do we need?',
          createdAt: DateTime.now(),
        ),
      );

      dead.emit(const AcpUpdate.error(_resourceNotFound));
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(fresh.prompts, ['what env vars do we need?']);
      expect(fresh.forced, [true]);
      expect(runtime.outboundQueue, isEmpty);
      await runtime.disposeRuntime();
    });
  });
}
