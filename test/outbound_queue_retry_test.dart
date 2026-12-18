// A prompt sent while the host is mid-turn is queued, because ADSM refuses it
// with "agent is already running a turn". Draining only happened on focus,
// reconnect and turn_complete — miss all three and the message sat in the
// queue indefinitely while the chat showed it as sent.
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
import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/agent_session.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingSession implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();
  final List<String> prompts = [];
  final List<bool> forced = [];

  /// Refuse the next prompt as a repeat, emitting the update from inside
  /// `prompt()` exactly as [AdsmSession] does — the ordering is the bug.
  bool refuseAsDuplicate = false;

  /// With [refuseAsDuplicate]: the host is still on a turn, so the prompt
  /// stays open the way [AdsmSession] leaves it (no `_finishPrompt`).
  bool hostStillRunning = false;

  bool _promptActive = false;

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
  bool get isPromptActive => _promptActive;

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
    if (refuseAsDuplicate) {
      _promptActive = hostStillRunning;
      _updates.add(AcpUpdate.promptDuplicate(userMessageId ?? ''));
    }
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

ChatMessage _queued({
  String id = 'queued-1',
  Duration age = const Duration(minutes: 5),
}) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: MessageRole.user,
  content: 'did u finish?',
  // Recent: restore retires anything older than the recovery window.
  createdAt: DateTime.now().subtract(age),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    // The prompt path resolves image attachments against the documents dir.
    final tmp = Directory.systemTemp.createTempSync('outbound-queue-test');
    addTearDown(() => tmp.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
  });

  test('a queued prompt is delivered by the periodic retry', () async {
    final db = await _dbWithChat();
    await db.setOutboundQueue('chat', [_queued()]);
    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );
    await runtime.restoreOutboundQueue();

    expect(runtime.hasUndeliveredOutbound, isTrue);

    runtime.retryPendingOutbound();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(session.prompts, ['did u finish?']);
    expect(runtime.outboundQueue, isEmpty);

    await runtime.disposeRuntime();
  });

  test('the retry stands down while the host is mid-turn', () async {
    final db = await _dbWithChat();
    await db.setOutboundQueue('chat', [_queued()]);
    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );
    await runtime.restoreOutboundQueue();
    runtime.remoteTurnActive = true;

    expect(runtime.hasUndeliveredOutbound, isFalse);

    runtime.retryPendingOutbound();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(session.prompts, isEmpty);
    expect(runtime.outboundQueue, hasLength(1));

    // Once the turn ends the next sweep picks it up.
    runtime.remoteTurnActive = false;
    runtime.retryPendingOutbound();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(session.prompts, ['did u finish?']);

    await runtime.disposeRuntime();
  });

  group('restoring the durable queue', () {
    // Observed on 2026-12-18: 16 chats each carried one queued message from
    // weeks earlier. Every connect re-sent it (the host logged "ignoring
    // repeat"), after first re-stamping the bubble to now — so an old
    // question kept appearing at the bottom of the chat, ahead of the real one.
    test('retires a message older than the recovery window', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [
        _queued(id: 'stale', age: const Duration(days: 16)),
        _queued(id: 'fresh'),
      ]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      expect(runtime.outboundQueue.map((m) => m.id), ['fresh']);
      expect((await db.getOutboundQueue('chat')).map((m) => m.id), [
        'fresh',
      ], reason: 'the retired entry must not come back on the next launch');

      await runtime.disposeRuntime();
    });

    test('retires a message the host has already confirmed', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      await db.setDeliveredUserIds('chat', ['queued-1']);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      expect(runtime.outboundQueue, isEmpty);
      expect(runtime.hasUndeliveredOutbound, isFalse);
      runtime.retryPendingOutbound();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(session.prompts, isEmpty, reason: 'nothing left to send');

      await runtime.disposeRuntime();
    });

    test('keeps a recent unconfirmed message', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      expect(runtime.outboundQueue, hasLength(1));
      expect(await db.getOutboundQueue('chat'), hasLength(1));

      await runtime.disposeRuntime();
    });
  });

  group('reconciling against what the host already has', () {
    // The host records a user turn and acks before the long ACP call, so a
    // bridge that dies around the ack makes the app requeue a message that
    // landed. Resending it re-prompts the agent on the next reconnect, which
    // reads as the agent starting work on its own. Observed for real: id
    // 9f971f0c… sat queued while the host transcript already held it.
    test('a message the host already has is dropped, not resent', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      )..hostMessageIdsProbe = () async => {'queued-1'};
      await runtime.restoreOutboundQueue();

      final dropped = await runtime.reconcileOutboundQueue();

      expect(dropped, 1);
      expect(runtime.outboundQueue, isEmpty);
      expect(await db.getOutboundQueue('chat'), isEmpty);
      expect(session.prompts, isEmpty, reason: 'must not be sent again');

      await runtime.disposeRuntime();
    });

    test('a message the host never saw is kept and still delivers', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      )..hostMessageIdsProbe = () async => {'something-else'};
      await runtime.restoreOutboundQueue();

      expect(await runtime.reconcileOutboundQueue(), 0);
      expect(runtime.outboundQueue, hasLength(1));

      runtime.retryPendingOutbound();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.prompts, ['did u finish?']);

      await runtime.disposeRuntime();
    });

    test('a failed probe keeps the message rather than losing it', () async {
      // Resending is recoverable; dropping a message the host never got is not.
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      )..hostMessageIdsProbe = () async => throw StateError('bridge down');
      await runtime.restoreOutboundQueue();

      expect(await runtime.reconcileOutboundQueue(), 0);
      expect(runtime.outboundQueue, hasLength(1));

      await runtime.disposeRuntime();
    });

    test('an empty host transcript drops nothing', () async {
      // A host that answers "I have no messages" is not evidence of delivery.
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      )..hostMessageIdsProbe = () async => <String>{};
      await runtime.restoreOutboundQueue();

      expect(await runtime.reconcileOutboundQueue(), 0);
      expect(runtime.outboundQueue, hasLength(1));

      await runtime.disposeRuntime();
    });

    test('reconciling an empty queue asks the host nothing', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession();
      var asked = 0;
      final runtime =
          ChatSessionRuntime(chatId: 'chat', session: session, db: db)
            ..hostMessageIdsProbe = () async {
              asked++;
              return <String>{};
            };
      await runtime.restoreOutboundQueue();

      expect(await runtime.reconcileOutboundQueue(), 0);
      expect(asked, 0);

      await runtime.disposeRuntime();
    });
  });

  group('a message the host has already run', () {
    // Reconnecting without the reply in hand left the transcript ending on a
    // user bubble, so recovery re-sent it and the agent answered the same
    // question again — on every single connect.
    test('is not offered again once the host has confirmed it', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      final sent = ChatMessage(
        id: 'm-1',
        chatId: 'chat',
        role: MessageRole.user,
        content: 'where are we?',
        // Older than the 12s race guard, so recovery is willing to act.
        createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
      );
      await runtime.appendUserMessage(sent);

      // Nothing has confirmed it, so recovery is right to send it again.
      await runtime.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(session.prompts, ['where are we?']);

      // Now the host acks it. The reply still has not arrived, so the
      // transcript still ends on the user bubble and recovery runs again.
      session.emit(const AcpUpdate.promptAccepted('m-1'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      runtime.promptInFlight = false;
      runtime.remoteTurnActive = false;

      await runtime.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        session.prompts,
        hasLength(1),
        reason: 'delivered — the reply is just not back yet',
      );
      expect(runtime.outboundQueue, isEmpty);
      expect(runtime.deliveryError, isNull);

      await runtime.disposeRuntime();
    });

    test('stops looking busy when the host refuses the repeat', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      runtime
        ..promptInFlight = true
        ..remoteTurnActive = true
        ..sendingToHost = true
        ..deliveryError = 'Message may not have reached the host.';

      session.emit(const AcpUpdate.promptDuplicate('m-1'));
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Nothing new is coming for it, so the chat must not sit on Thinking.
      expect(runtime.promptInFlight, isFalse);
      expect(runtime.remoteTurnActive, isFalse);
      expect(runtime.sendingToHost, isFalse);
      expect(runtime.activityLabel, isNull);
      expect(runtime.deliveryError, isNull);

      await runtime.disposeRuntime();
    });

    // The refusal comes back from inside `prompt()`, so the handler clearing
    // the busy chrome ran *before* the send path reached its "delivered —
    // keep Thinking" tail and set the flags straight back. It also cancelled
    // the watchdog on its way past, so nothing was left to notice and the
    // chat sat on Working for as long as the app stayed open.
    test('does not go back to looking busy after the refusal', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession()..refuseAsDuplicate = true;
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      await runtime.appendUserMessage(
        ChatMessage(
          id: 'm-1',
          chatId: 'chat',
          role: MessageRole.user,
          content: 'where are we?',
          createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
      );

      await runtime.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(session.prompts, ['where are we?']);
      expect(
        runtime.isWorking,
        isFalse,
        reason: 'the host refused it — no turn is coming',
      );
      expect(runtime.activityLabel, isNull);

      await runtime.disposeRuntime();
    });

    // Suppressing the chrome is scoped to the send that was refused; the
    // next message is a real turn and has to look like one.
    test('a later message still shows as working', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession()..refuseAsDuplicate = true;
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      await runtime.appendUserMessage(
        ChatMessage(
          id: 'm-1',
          chatId: 'chat',
          role: MessageRole.user,
          content: 'where are we?',
          createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
      );
      await runtime.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(runtime.isWorking, isFalse);

      session.refuseAsDuplicate = false;
      await runtime.prompt('and now?');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(session.prompts, ['where are we?', 'and now?']);
      expect(runtime.isWorking, isTrue);

      await runtime.disposeRuntime();
    });

    // A tool row the host never closed keeps the chat reading as busy on its
    // own. Cancelling the watchdog on the way past then leaves nothing to
    // notice, which is "Agent is busy" with an idle host behind it.
    test('keeps a watchdog while a tool row is still open', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession()..refuseAsDuplicate = true;
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();
      await runtime.restoreOutboundQueue();
      session.emit(
        AcpUpdate.toolCall(
          const ToolCallState(toolCallId: 't-1', title: 'Polling…'),
        ),
      );
      // Active tool writes are debounced before they land.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(
        runtime.hasActiveTools,
        isTrue,
        reason: 'the host never closed it',
      );

      await runtime.forceRun(messageId: 'queued-1');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(runtime.isWorking, isTrue, reason: 'the tool is still open');
      expect(
        runtime.hasBusyWatchdog,
        isTrue,
        reason: 'still busy, so something must be watching',
      );

      await runtime.disposeRuntime();
    });

    // The host refusing a repeat still costs a visible send: the message goes
    // out again, the chat locks on "Agent is busy", and the device spends a
    // round trip to be told what it already knew. The device has to remember
    // across launches, which is the one time an in-memory list is empty.
    test('is not sent again after the app restarts', () async {
      final db = await _dbWithChat();
      final sent = ChatMessage(
        id: 'm-1',
        chatId: 'chat',
        role: MessageRole.user,
        content: 'where are we?',
        createdAt: DateTime.now().subtract(const Duration(minutes: 5)),
      );

      final first = _RecordingSession();
      final before = ChatSessionRuntime(chatId: 'chat', session: first, db: db);
      before.startListening();
      await before.appendUserMessage(sent);
      await before.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(first.prompts, ['where are we?'], reason: 'nothing knew it yet');
      await before.disposeRuntime();

      // Relaunch: a brand new runtime over the same database.
      final second = _RecordingSession();
      final after = ChatSessionRuntime(chatId: 'chat', session: second, db: db);
      after.startListening();
      await after.restoreDeliveredUserIds();
      await after.hydrateFromMessagesAsync([sent]);

      await after.recoverTrailingUserPromptIfStuck();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(
        second.prompts,
        isEmpty,
        reason: 'this device already handed it over',
      );
      expect(after.isWorking, isFalse);
      expect(after.deliveryError, isNull);

      await after.disposeRuntime();
    });

    // The refusal can also say the host is mid-turn on that very message —
    // then the chat is right to stay busy, and the turn's own events will end
    // it. It must still have a watchdog, in case they never arrive.
    test('stays busy, and watched, while the host is still on it', () async {
      final db = await _dbWithChat();
      final session = _RecordingSession()
        ..refuseAsDuplicate = true
        ..hostStillRunning = true;
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      runtime.startListening();

      await runtime.prompt('where are we?');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(session.prompts, ['where are we?']);
      expect(runtime.isWorking, isTrue, reason: 'the host said running');
      expect(runtime.hasBusyWatchdog, isTrue);
      expect(runtime.deliveryError, isNull);

      await runtime.disposeRuntime();
    });

    test('Force run still repeats it on purpose', () async {
      // The way back when a turn died without answering.
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      await runtime.forceRun();

      expect(session.prompts, ['did u finish?']);
      expect(session.forced, [isTrue]);

      await runtime.disposeRuntime();
    });

    test('an automatic retry never forces', () async {
      final db = await _dbWithChat();
      await db.setOutboundQueue('chat', [_queued()]);
      final session = _RecordingSession();
      final runtime = ChatSessionRuntime(
        chatId: 'chat',
        session: session,
        db: db,
      );
      await runtime.restoreOutboundQueue();

      runtime.retryPendingOutbound();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(session.forced, [isFalse]);

      await runtime.disposeRuntime();
    });
  });

  test('an empty queue is a no-op', () async {
    final db = await _dbWithChat();
    final session = _RecordingSession();
    final runtime = ChatSessionRuntime(
      chatId: 'chat',
      session: session,
      db: db,
    );
    await runtime.restoreOutboundQueue();

    expect(runtime.hasUndeliveredOutbound, isFalse);
    runtime.retryPendingOutbound();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(session.prompts, isEmpty);

    await runtime.disposeRuntime();
  });
}
