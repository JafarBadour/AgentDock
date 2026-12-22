// Mounting the chat screen.
//
// PR #42 reported this as impossible: `_bootstrap`'s SQLite futures never
// resolve under `pump`, so `pumpWidget(ChatScreen(...))` sat on its spinner
// forever and the screen — the one the whole app is for — had no test that
// built it at all. The fix is not a change to the screen: it is an in-memory
// database, a seeded `ActiveAcpSessions`, and letting the real event loop run
// between pumps.
import 'dart:async';
import 'dart:io';

import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_mode.dart';
import 'package:agenthorde/data/models/agent_model.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/features/agents/chat_composer.dart';
import 'package:agenthorde/features/agents/chat_screen.dart';
import 'package:agenthorde/features/agents/permission_prompt_bar.dart';
import 'package:agenthorde/services/agent_session.dart';
import 'package:agenthorde/services/background_keep_alive.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:agenthorde/services/gcp_speech_service.dart';
import 'package:agenthorde/services/local_notification_service.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A transport that answers nothing: the screen never opens one in these
/// tests, and a runtime needs one to exist.
class _IdleSession implements AgentSession {
  final _updates = StreamController<AcpUpdate>.broadcast();

  @override
  Stream<AcpUpdate> get updates => _updates.stream;

  @override
  String? sessionId = 'session-1';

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
  bool get resumedInPlace => false;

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
  Future<void> close() async {
    await _updates.close();
  }
}

/// A live runtime that records what the screen asked it to do, with the parts
/// that reach for a host or SQLite stubbed out.
class _RecordingRuntime extends ChatSessionRuntime {
  _RecordingRuntime({required super.chatId, required super.db})
    : super(session: _IdleSession());

  final prompts = <({String text, List<ChatImageRef> images})>[];
  final answered = <({Object requestId, String optionId})>[];
  var resumes = 0;

  @override
  Future<void> enqueueOrPrompt(
    String text, {
    List<ChatImageRef> images = const [],
  }) async {
    prompts.add((text: text, images: images));
  }

  @override
  void resolvePermission(Object requestId, String optionId) {
    answered.add((requestId: requestId, optionId: optionId));
    pendingPermission = null;
    notifyListeners();
  }

  // Both reach for the host on bind; neither says anything about the screen.
  @override
  void resumeOutboundQueue() => resumes++;

  @override
  Future<void> recoverTrailingUserPromptIfStuck() async {}

  @override
  Future<void> resyncBusyFromHost() async {}

  /// Raise a permission request the way an ACP `session/request_permission`
  /// would.
  void askPermission(PendingPermissionRequest request) {
    pendingPermission = request;
    notifyListeners();
  }
}

/// [ActiveAcpSessions] a test can put a runtime into without a transport.
class _SeededSessions extends ActiveAcpSessions {
  _SeededSessions(super.db)
    : super(
        keepAlive: BackgroundKeepAlive(),
        notifications: LocalNotificationService(),
        isChatFocused: (_) => true,
      );

  void seed(String chatId, ChatSessionRuntime runtime) {
    state = {...state, chatId: runtime};
  }
}

/// A speech service that is always available and counts the calls, so a hold
/// on the composer can be followed into the recorder without a microphone.
class _FakeSpeech extends GcpSpeechService {
  _FakeSpeech() : super(SecureStore());
  int starts = 0;
  int stops = 0;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<void> start() async => starts++;
  @override
  Future<String> stopAndTranscribe() async {
    stops++;
    return '';
  }
  @override
  Future<void> cancel() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late _SeededSessions sessions;
  late _FakeSpeech speech;

  setUp(() async {
    speech = _FakeSpeech();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => Directory.systemTemp.createTempSync('chat-screen').path,
        );
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    sessions = _SeededSessions(db);
    final now = DateTime.utc(2026, 12, 18, 9);
    await db.upsertHost(
      Host(
        id: 'h1',
        alias: 'box',
        hostname: 'box.example',
        username: 'u',
        createdAt: now,
      ),
    );
    await db.upsertRepo(
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'agentic-phone',
        remotePath: '/home/u/agentic-phone',
        createdAt: now,
      ),
    );
    await db.upsertChat(
      Chat(
        id: 'c1',
        repoId: 'r1',
        title: 'refactor the composer',
        provider: AgentProvider.claude,
        createdAt: now,
        updatedAt: now,
      ),
    );
    addTearDown(() async => (await db.database).close());
  });

  /// The screen under a scope that owns an in-memory database and a
  /// pre-seeded session map.
  ///
  /// [open] closes the chat without tearing the scope down, which is what
  /// navigating away actually does — the providers outlive the screen.
  Widget app({bool open = true}) => ProviderScope(
    overrides: [
      appDatabaseProvider.overrideWithValue(db),
      activeAcpSessionsProvider.overrideWith((ref) => sessions),
      gcpSpeechServiceProvider.overrideWithValue(speech),
    ],
    child: MaterialApp(
      theme: buildAppTheme(),
      home: open ? const ChatScreen(chatId: 'c1') : const SizedBox.shrink(),
    ),
  );

  /// Mount and let the real event loop run until bootstrap has painted.
  ///
  /// `_bootstrap` awaits four SQLite reads; sqflite's futures only complete on
  /// the real event loop, which `pump` does not run — hence `runAsync` between
  /// pumps rather than `pumpAndSettle`.
  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(app());
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (find.byType(ChatComposer).evaluate().isNotEmpty) return;
    }
    fail('chat screen never finished bootstrapping');
  }

  /// Unmount so the screen cancels its own timers before the test ends.
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(app(open: false));
    // `dispose` defers the focus clear by a frame: providers must not change
    // mid-`finalizeTree`.
    await tester.pump(const Duration(milliseconds: 1));
  }

  testWidgets('it paints the conversation it was given', (tester) async {
    await mount(tester);

    expect(find.text('refactor the composer'), findsOneWidget);
    expect(find.textContaining('agentic-phone · Claude'), findsOneWidget);
    // Not connected on open: SSH and remote sync contend with frames, so
    // connect happens on send or an explicit tap.
    expect(find.byIcon(Icons.link), findsOneWidget);

    await unmount(tester);
  });

  testWidgets('leaving the chat saves the draft it was holding',
      (tester) async {
    // Regression: `dispose` read `ref` for `detachUi`, and Riverpod refuses
    // `ref` once the element is unmounted — so every close of a chat threw
    // before reaching the draft save, the timer cancels and the recorder
    // teardown below it.
    await mount(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
      listen: false,
    );

    await tester.enterText(find.byType(TextField), 'half a thought');
    await tester.pump();
    await unmount(tester);

    expect(container.read(chatComposerDraftsProvider)['c1'], 'half a thought');
  });

  testWidgets('phone: holding the send circle in the real screen records',
      (tester) async {
    // The composer-only test passes; this one holds the button inside the
    // whole ChatScreen tree, where a wrapping recognizer could win the
    // gesture arena and make the hold do nothing on a phone.
    ChatComposer.debugHoldToTalkOverride = true;
    addTearDown(() => ChatComposer.debugHoldToTalkOverride = null);
    final runtime = _RecordingRuntime(chatId: 'c1', db: db);
    sessions.seed('c1', runtime);

    await mount(tester);

    final mic = find.byIcon(Icons.mic_none_outlined);
    expect(mic, findsOneWidget);
    final gesture = await tester.startGesture(tester.getCenter(mic));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await tester.pump();
    await tester.pump();
    expect(speech.starts, 1, reason: 'the hold must reach the recorder');

    await gesture.up();
    await tester.pump();
    await tester.pump();
    expect(speech.stops, 1, reason: 'letting go must stop and transcribe');
    await unmount(tester);
  });

  testWidgets('type a message, hit send, and the runtime is asked to run it',
      (tester) async {
    final runtime = _RecordingRuntime(chatId: 'c1', db: db);
    sessions.seed('c1', runtime);

    await mount(tester);

    await tester.enterText(find.byType(TextField), 'split the chat screen');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();

    expect(runtime.prompts.single.text, 'split the chat screen');
    expect(runtime.prompts.single.images, isEmpty);
    // The composer empties immediately — it never waits on the host.
    expect(find.text('split the chat screen'), findsNothing);

    await unmount(tester);
  });

  testWidgets('a permission request shows the bar, and Allow answers it',
      (tester) async {
    final runtime = _RecordingRuntime(chatId: 'c1', db: db);
    sessions.seed('c1', runtime);

    await mount(tester);
    expect(find.byType(PermissionPromptBar), findsNothing);

    runtime.askPermission(
      const PendingPermissionRequest(
        requestId: 'req-1',
        title: 'Run a shell command',
        description: 'rm -rf build',
        options: [
          PermissionOption(
            optionId: 'allow-once',
            name: 'Allow once',
            kind: 'allow_once',
          ),
          PermissionOption(
            optionId: 'reject-once',
            name: 'Reject',
            kind: 'reject_once',
          ),
        ],
      ),
    );
    await tester.pump();

    expect(find.byType(PermissionPromptBar), findsOneWidget);
    expect(find.text('Run a shell command'), findsOneWidget);
    expect(find.text('rm -rf build'), findsOneWidget);

    await tester.tap(find.text('Allow'));
    // The answer clears the prompt, which is not urgent chrome — the screen
    // coalesces runtime notifications at ~3 Hz.
    await tester.pump(const Duration(milliseconds: 400));

    expect(runtime.answered.single.requestId, 'req-1');
    expect(runtime.answered.single.optionId, 'allow-once');
    expect(find.byType(PermissionPromptBar), findsNothing);

    await unmount(tester);
  });
}
