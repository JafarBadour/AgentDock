// The outbound queue is the only thing holding a message the agent has not
// answered yet, so every handoff into and out of it has to be exact. These
// cover the ones the 2026-12-18 review found leaking: two drains racing for
// the same turn, a superseded prompt dropped without a requeue, the promoted
// bubble being sent with two different timestamps, a lost-session reclaim that
// walked past tool-only turns, an imported queue overwritten from memory, and
// an unfocused chat that could never open a transport to drain.
import 'dart:async';
import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_mode.dart';
import 'package:agenthorde/data/models/agent_model.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/models/tool_call_state.dart';
import 'package:agenthorde/services/agent_session.dart';
import 'package:agenthorde/services/agentdock_service.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingSession implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();
  final List<String> prompts = [];
  final List<DateTime?> stamps = [];

  /// Hold `prompt()` open so a second drain can be attempted mid-send.
  Completer<void>? gate;

  void emit(AcpUpdate update) => _updates.add(update);

  @override
  Stream<AcpUpdate> get updates => _updates.stream;

  @override
  String? sessionId = 'test';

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
    stamps.add(userCreatedAt);
    final g = gate;
    if (g != null) await g.future;
  }

  @override
  Future<void> cancel() async {}

  @override
  Future<void> setMode(AgentSessionMode next) async => mode = next;

  @override
  Future<void> setModel(String modelId) async {}

  @override
  void setPermissionPolicy(PermissionPolicy policy) =>
      permissionPolicy = policy;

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

ChatMessage _user(
  String id, {
  String content = 'did u finish?',
  Duration age = const Duration(minutes: 5),
}) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: MessageRole.user,
  content: content,
  createdAt: DateTime.now().subtract(age),
);

ChatMessage _assistant(
  String id, {
  String content = 'done',
  Duration age = const Duration(minutes: 4),
}) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: MessageRole.assistant,
  content: content,
  createdAt: DateTime.now().subtract(age),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final tmp = Directory.systemTemp.createTempSync('queue-handoff-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
  });

  group('claiming the turn before the first await', () {
    // Both drains pulled from the queue and then awaited, so a second drain —
    // or the user pressing send — passed the same `promptInFlight` check.
    // Two session.prompts raced and the host refused the loser with "already
    // running", bouncing its message back for the next sweep to race again.
    test('a second drain cannot start while the first is sending', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_user('q1'), _user('q2')]);
      final session = _RecordingSession()..gate = Completer<void>();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      runtime.resumeOutboundQueue();
      // Mid-send, before anything has awaited back.
      runtime.resumeOutboundQueue();
      runtime.retryPendingOutbound();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(session.prompts, hasLength(1));
      expect(
        runtime.outboundQueue.map((m) => m.id),
        ['q2'],
        reason: 'the second message waits its turn rather than racing',
      );

      session.gate!.complete();
      await runtime.disposeRuntime();
    });

    test('a user send cannot barge past a drain mid-send', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_user('q1')]);
      final session = _RecordingSession()..gate = Completer<void>();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      runtime.resumeOutboundQueue();
      await runtime.prompt('and another thing');
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(session.prompts, hasLength(1));
      expect(runtime.outboundQueue, hasLength(1), reason: 'the send queued');

      session.gate!.complete();
      await runtime.disposeRuntime();
    });
  });

  group('a prompt superseded before it ran', () {
    // It returned silently. The bubble was already in the transcript, nothing
    // had been sent, and nothing was left holding the message.
    test('goes back on the queue instead of vanishing', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_user('q1')]);
      final session = _RecordingSession()..gate = Completer<void>();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      // First send is in flight and holds the prompt chain.
      runtime.resumeOutboundQueue();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(session.prompts, hasLength(1));

      // A second prompt chains behind it, then Force run breaks the chain.
      unawaited(runtime.prompt('second question'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await runtime.forceRun(messageId: 'nothing-queued');
      session.gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(
        runtime.outboundQueue.map((m) => m.content),
        contains('second question'),
        reason: 'the superseded prompt must still be somewhere',
      );
      expect(
        await db.getOutboundQueue('chat'),
        isNotEmpty,
        reason: 'and must survive a relaunch',
      );

      await runtime.disposeRuntime();
    });
  });

  group('promoting a queued message', () {
    // The row was restamped to now so it sorts after the turn that finished,
    // but the host was told the original clock — so the same message sat
    // somewhere else in the thread on every other device.
    test('sends the stamp the transcript got, not the original', () async {
      final db = await _dbWithChat();
      final queued = _user('q1', age: const Duration(hours: 3));
      await db.setOutboundQueue('chat', [queued]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      runtime.resumeOutboundQueue();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final stored = await db.getMessage('q1');
      expect(stored, isNotNull);
      expect(session.stamps, hasLength(1));
      expect(
        session.stamps.single!.toUtc(),
        stored!.createdAt.toUtc(),
        reason: 'host and device must agree where the bubble belongs',
      );
      expect(session.stamps.single!.isAfter(queued.createdAt), isTrue);

      await runtime.disposeRuntime();
    });
  });

  group('reclaiming a turn lost with its session', () {
    // The walk stopped at the first non-empty assistant message and skipped
    // everything on the way, so a turn answered with tool calls alone was
    // invisible — and every question before it was force-resent too.
    test('stops at a turn the agent answered with tools only', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      await runtime.hydrateFromMessagesAsync([
        _user('old', content: 'refactor the parser'),
      ]);
      // That turn ran: a tool row, no assistant text.
      session.emit(
        AcpUpdate.toolCall(
          const ToolCallState(
            toolCallId: 't-1',
            title: 'Edit parser.dart',
            status: 'completed',
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await runtime.appendUserMessage(_user('new', content: 'and now tests'));

      // The ACP session turns out to be gone.
      session.emit(const AcpUpdate.error('Session not found'));
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(
        runtime.outboundQueue.map((m) => m.id),
        ['new'],
        reason: 'only the turn that was actually in flight comes back',
      );

      await runtime.disposeRuntime();
    });

    test('still reclaims the trailing user turn', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      await runtime.hydrateFromMessagesAsync([
        _user('old', age: const Duration(minutes: 10)),
        _assistant('a1', age: const Duration(minutes: 8)),
        _user('new', content: 'and now tests'),
      ]);

      session.emit(const AcpUpdate.error('Session not found'));
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(runtime.outboundQueue.map((m) => m.id), ['new']);

      await runtime.disposeRuntime();
    });
  });

  group('absorbing another device\'s queue', () {
    // The catalog sync writes the imported queue straight to SQLite, which a
    // live runtime then overwrites from memory on its next persist.
    test('merges in memory and persists, keeping both sides', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_user('mine')]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      await runtime.absorbImportedQueue([
        _user('mine'),
        _user('theirs', content: 'from the Mac'),
      ]);

      expect(runtime.outboundQueue.map((m) => m.id), ['mine', 'theirs']);
      expect((await db.getOutboundQueue('chat')).map((m) => m.id), [
        'mine',
        'theirs',
      ]);

      await runtime.disposeRuntime();
    });

    test('ignores an entry this device has already delivered', () async {
      final db = await _dbWithChat();
      await db.setDeliveredUserIds('chat', ['theirs']);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      await runtime.absorbImportedQueue([_user('theirs')]);

      expect(runtime.outboundQueue, isEmpty);

      await runtime.disposeRuntime();
    });
  });

  group('an unfocused chat with work waiting', () {
    // Every drain point needs a live session, so a runtime closed with
    // something queued had nothing that would ever send it: the message sat
    // for days while the chat showed it as sent.
    test('gets one reconnect to drain, and only one', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_user('q1')]);
      final session = _RecordingSession();
      var factoryCalls = 0;
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
        shouldAutoReconnect: () => false,
        sessionFactory: () async {
          factoryCalls++;
          throw StateError('host unreachable');
        },
      );
      await runtime.restoreOutboundQueue();
      runtime.closed = true;

      runtime.resume();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(factoryCalls, 1, reason: 'the queue is worth one attempt');

      // Repeated wakeups must not keep dialling a host that is switched off.
      for (var i = 0; i < 3; i++) {
        runtime.resume();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(factoryCalls, 1);

      await runtime.disposeRuntime();
    });

    test('an empty queue still does not wake the chat', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession();
      var factoryCalls = 0;
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
        shouldAutoReconnect: () => false,
        sessionFactory: () async {
          factoryCalls++;
          return session;
        },
      );
      await runtime.restoreOutboundQueue();
      runtime.closed = true;

      runtime.resume();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(factoryCalls, 0);

      await runtime.disposeRuntime();
    });
  });

  group('pushing the transcript while something is queued', () {
    // pushChatById only skipped the transcript write when the host owned the
    // transcript — false exactly when a message is queued. The queued row
    // landed on the host, and the runtime's reconcile read it back as already
    // delivered and dropped it: the message vanished, unanswered.
    //
    // The push now hands its rows to `transcript.sync`, which merges by id
    // instead of rewriting the file, so the queued row can be dropped out of
    // the middle rather than cutting everything after it. The end-to-end path
    // is covered in `transcript_single_writer_test.dart`.
    test('the queued row is dropped and its neighbours still travel', () {
      final messages = [
        _user('m1'),
        _assistant('m2'),
        _user('queued'),
        _assistant('m4'),
      ];
      expect(
        AgentDockService.withoutQueued(messages, {'queued'}).map((m) => m.id),
        ['m1', 'm2', 'm4'],
      );
    });

    test('nothing is held back when the queue is empty', () {
      final messages = [_user('m1'), _assistant('m2')];
      expect(
        AgentDockService.withoutQueued(messages, const {}),
        same(messages),
      );
    });
  });
}
