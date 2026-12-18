// A host's `running` can outlive the work: the agent process dies, or a turn
// ends without the journal saying so. The app used to keep the busy chrome
// up for as long as the flag stayed, which reads as "still going" — so
// nobody looked. Now the host says how long the agent has been silent, and
// past the runtime's patience the chat is shown idle instead.
import 'dart:async';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_mode.dart';
import 'package:agenthorde/data/models/agent_model.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/agent_session.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingSession implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();

  void push(AcpUpdate u) => _updates.add(u);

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

Future<AppDatabase> _db() async {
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

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<(ChatSessionRuntime, _RecordingSession)> build() async {
    final session = _RecordingSession();
    final rt = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: await _db(),
    );
    rt.startListening();
    return (rt, session);
  }

  test('a running with recent output is shown as working', () async {
    final (rt, session) = await build();
    session.push(
      const AcpUpdate.daemonStatus('running', idleFor: Duration(seconds: 40)),
    );
    await _settle();
    expect(rt.isWorking, isTrue);
    expect(rt.hostRunningStale, isFalse);
    await rt.disposeRuntime();
  });

  test('a running with no output past the patience is shown idle', () async {
    final (rt, session) = await build();
    session.push(
      AcpUpdate.daemonStatus(
        'running',
        idleFor:
            ChatSessionRuntime.staleRunningAfter + const Duration(minutes: 1),
      ),
    );
    await _settle();
    expect(rt.isWorking, isFalse);
    expect(rt.hostRunningStale, isTrue);
    expect(rt.activityLabel, isNull);
    await rt.disposeRuntime();
  });

  test('a stale running is undone by fresh output', () async {
    final (rt, session) = await build();
    session.push(
      AcpUpdate.daemonStatus(
        'running',
        idleFor: ChatSessionRuntime.staleRunningAfter * 3,
      ),
    );
    await _settle();
    expect(rt.isWorking, isFalse);

    session.push(const AcpUpdate.delta('still here'));
    await _settle();
    expect(rt.isWorking, isTrue);
    expect(rt.hostRunningStale, isFalse);
    await rt.disposeRuntime();
  });

  test(
    'a host that cannot say how old a running is keeps the old behaviour',
    () async {
      final (rt, session) = await build();
      session.push(const AcpUpdate.daemonStatus('running'));
      await _settle();
      expect(rt.isWorking, isTrue);
      expect(rt.hostRunningStale, isFalse);
      await rt.disposeRuntime();
    },
  );

  // The age used to be carried forward in local time between 30-second polls,
  // which meant trusting two clocks to agree. The host now restates it every
  // 10 seconds, so the app only ever reads the number it was handed — see
  // host_tick_test for the session side.

  group('reconnecting onto a bridge that already knows', () {
    // `replaceSession` used to spend an `agents.list` round trip working out
    // whether the turn it missed was still running. The daemon pushes a tick
    // on `session.subscribe`, so the answer is usually in hand before the new
    // session reaches the runtime — and when it is not, nothing is asserted.
    late StreamController<List<int>> out;

    setUp(() => out = StreamController<List<int>>());
    tearDown(() async {
      if (!out.isClosed) await out.close();
    });

    Future<(ChatSessionRuntime, AdsmSession)> reconnect(
      List<Map<String, Object?>> chats,
    ) async {
      final client = AdsmClient.overStreams(out.stream, const Stream.empty());
      final adsm = AdsmSession.forTesting(
        host: Host(
          id: 'host',
          alias: 'host',
          hostname: 'example.com',
          username: 'test',
          createdAt: DateTime.utc(2026),
        ),
        chatId: 'chat',
        client: client,
      );
      if (chats.isNotEmpty) {
        adsm.applyTick(HostTick.parse({'chats': chats})!);
      }
      final (rt, _) = await build();
      rt.replaceSession(adsm);
      await _settle();
      return (rt, adsm);
    }

    test('a turn the host still has keeps the busy chrome', () async {
      final (rt, _) = await reconnect([
        {'chatId': 'chat', 'status': 'running', 'lastEventAgeSec': 6},
      ]);
      expect(rt.isWorking, isTrue);
      expect(rt.activityLabel, 'Working on host…');
      await rt.disposeRuntime();
    });

    test('a turn that ended while we were away does not', () async {
      final (rt, _) = await reconnect([
        {'chatId': 'chat', 'status': 'idle', 'lastEventAgeSec': 120},
      ]);
      expect(rt.isWorking, isFalse);
      expect(rt.activityLabel, isNull);
      await rt.disposeRuntime();
    });

    test('a running that outlived its work reads idle on reconnect', () async {
      final (rt, _) = await reconnect([
        {
          'chatId': 'chat',
          'status': 'running',
          'lastEventAgeSec':
              (ChatSessionRuntime.staleRunningAfter + const Duration(minutes: 5))
                  .inSeconds,
        },
      ]);
      expect(rt.isWorking, isFalse);
      expect(rt.hostRunningStale, isTrue);
      await rt.disposeRuntime();
    });

    test('a host that has not ticked yet asserts nothing', () async {
      // The first connect subscribes after `ensureAdsm`, so there is always a
      // window with no tick. Unknown is not dead, and not running either.
      final (rt, _) = await reconnect(const []);
      expect(rt.isWorking, isFalse);
      expect(rt.hostStopped, isFalse);
      expect(rt.hostRunningStale, isFalse);
      await rt.disposeRuntime();
    });
  });
}
