// A bridge that dies mid-turn stops the event stream, but the host keeps
// writing the agent's output to messages/<chatId>.jsonl. Observed on
// 2026-12-18: the app stopped receiving at 05:03 while the agent worked until
// 05:05, and reconnect rebuilt the transport without ever asking for the gap.
// Those two minutes of work existed on the host and were never shown.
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
import 'package:agenthorde/services/agent_session.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _IdleSession implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();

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
  }) async {}

  @override
  Future<void> cancel() async {}

  @override
  Future<void> setMode(AgentSessionMode next) async {}

  @override
  void setPermissionPolicy(PermissionPolicy policy) {}

  @override
  void resolvePermission(Object requestId, String optionId) {}

  @override
  void cancelOpenPermissions() {}

  @override
  Future<void> setModel(String modelId) async {}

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

ChatMessage _msg(String id, String body, {int minute = 0, MessageRole? role}) =>
    ChatMessage(
      id: id,
      chatId: 'chat',
      role: role ?? MessageRole.assistant,
      content: body,
      createdAt: DateTime.utc(2026, 1, 1, 10, minute),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final tmp = Directory.systemTemp.createTempSync('host-backfill-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
  });

  /// Wire a runtime to a fake host holding [hostRows].
  ///
  /// Returns the runtime plus the ids the host was actually asked for, so a
  /// test can assert the transfer stayed proportional to the gap.
  ({ChatSessionRuntime runtime, List<List<String>> fetched}) makeRuntime(
    AppDatabase db,
    List<ChatMessage> hostRows,
  ) {
    final fetched = <List<String>>[];
    final runtime =
        ChatSessionRuntime(chatId: 'chat', session: _IdleSession(), db: db)
          ..hostIndexProbe = ((limit) async => [for (final m in hostRows) m.id])
          ..hostFetchProbe = ((ids) async {
            fetched.add(List<String>.from(ids));
            return [
              for (final m in hostRows)
                if (ids.contains(m.id)) m,
            ];
          });
    return (runtime: runtime, fetched: fetched);
  }

  test('recovers the turns written while the bridge was down', () async {
    final db = await _dbWithChat();
    // The device saw the question and the first half of the answer.
    await db.insertMessage(
      _msg('u1', 'why is this failing?', minute: 0, role: MessageRole.user),
    );
    await db.insertMessage(_msg('a1', 'Checking the daemon log.', minute: 1));
    // The host kept recording after that.
    final host = [
      _msg('u1', 'why is this failing?', minute: 0, role: MessageRole.user),
      _msg('a1', 'Checking the daemon log.', minute: 1),
      _msg('a2', 'Found it: the reaper used the wrong clock.', minute: 2),
      _msg('a3', 'Pushed the fix.', minute: 3),
    ];
    final h = makeRuntime(db, host);

    final recovered = await h.runtime.backfillMissingFromHost();

    expect(recovered, 2);
    expect(h.fetched, [
      ['a2', 'a3'],
    ], reason: 'only the gap may cross the wire, not the whole tail');

    final stored = await db.listRecentMessages('chat', limit: 50);
    expect(stored.map((m) => m.id), ['u1', 'a1', 'a2', 'a3']);
    expect(
      h.runtime.entries.map((e) => e.messageId),
      containsAllInOrder(['a2', 'a3']),
      reason: 'a recovered turn must render, not just land in SQLite',
    );

    await h.runtime.disposeRuntime();
  });

  test('a caught-up device asks the host for nothing', () async {
    final db = await _dbWithChat();
    final host = [_msg('a1', 'all done', minute: 1)];
    await db.insertMessage(host.single);
    final h = makeRuntime(db, host);

    expect(await h.runtime.backfillMissingFromHost(), 0);
    expect(h.fetched, isEmpty);

    await h.runtime.disposeRuntime();
  });

  test('an empty host transcript is not treated as a gap', () async {
    final db = await _dbWithChat();
    await db.insertMessage(_msg('local-only', 'typed offline', minute: 1));
    final h = makeRuntime(db, const []);

    expect(await h.runtime.backfillMissingFromHost(), 0);
    expect(h.fetched, isEmpty);

    final stored = await db.listRecentMessages('chat', limit: 50);
    expect(stored.map((m) => m.id), [
      'local-only',
    ], reason: 'backfill only adds; it must never prune the local copy');

    await h.runtime.disposeRuntime();
  });

  test('a recovered turn sorts into its real place, not the bottom', () async {
    final db = await _dbWithChat();
    await db.insertMessage(_msg('a1', 'first', minute: 1));
    await db.insertMessage(_msg('a3', 'third', minute: 3));
    final page = await db.listRecentMessages('chat', limit: 50);

    final h = makeRuntime(db, [
      _msg('a1', 'first', minute: 1),
      _msg('a2', 'second', minute: 2),
      _msg('a3', 'third', minute: 3),
    ]);
    await h.runtime.hydrateFromMessagesAsync(page);

    expect(await h.runtime.backfillMissingFromHost(), 1);
    expect(h.runtime.entries.map((e) => e.messageId), ['a1', 'a2', 'a3']);

    await h.runtime.disposeRuntime();
  });

  test('a queued message is left for the outbound reconcile', () async {
    final db = await _dbWithChat();
    final queued = ChatMessage(
      id: 'q1',
      chatId: 'chat',
      role: MessageRole.user,
      content: 'send me the results',
      createdAt: DateTime.now().subtract(const Duration(minutes: 2)),
    );
    await db.setOutboundQueue('chat', [queued]);
    // The host's copy of a queued message is the landing record the outbound
    // reconcile reads — rendering it here would double the bubble.
    final h = makeRuntime(db, [queued, _msg('a9', 'real gap', minute: 9)]);
    await h.runtime.restoreOutboundQueue();

    expect(await h.runtime.backfillMissingFromHost(), 1);
    expect(h.fetched, [
      ['a9'],
    ]);

    await h.runtime.disposeRuntime();
  });

  test('a host that cannot answer leaves the chat untouched', () async {
    final db = await _dbWithChat();
    await db.insertMessage(_msg('a1', 'kept', minute: 1));
    final runtime =
        ChatSessionRuntime(chatId: 'chat', session: _IdleSession(), db: db)
          ..hostIndexProbe = ((limit) async => throw StateError('bridge down'))
          ..hostFetchProbe = ((ids) async => const []);

    expect(await runtime.backfillMissingFromHost(), 0);
    final stored = await db.listRecentMessages('chat', limit: 50);
    expect(stored.map((m) => m.id), ['a1']);

    await runtime.disposeRuntime();
  });

  test('two concurrent reconnects only backfill once', () async {
    final db = await _dbWithChat();
    var indexCalls = 0;
    final runtime =
        ChatSessionRuntime(chatId: 'chat', session: _IdleSession(), db: db)
          ..hostIndexProbe = ((limit) async {
            indexCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return ['a1'];
          })
          ..hostFetchProbe = ((ids) async => [
            _msg('a1', 'recovered', minute: 1),
          ]);

    final results = await Future.wait([
      runtime.backfillMissingFromHost(),
      runtime.backfillMissingFromHost(),
    ]);

    expect(indexCalls, 1);
    expect(results.where((n) => n > 0), hasLength(1));

    await runtime.disposeRuntime();
  });
}
