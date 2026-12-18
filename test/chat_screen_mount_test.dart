// Mounting the chat screen.
//
// PR #42 reported this as impossible: `_bootstrap`'s SQLite futures never
// resolve under `pump`, so `pumpWidget(ChatScreen(...))` sat on its spinner
// forever and the screen — the one the whole app is for — had no test that
// built it at all. The fix is not a change to the screen: it is an in-memory
// database, a seeded `ActiveAcpSessions`, and letting the real event loop run
// between pumps.
import 'dart:io';

import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/features/agents/chat_composer.dart';
import 'package:agenthorde/features/agents/chat_screen.dart';
import 'package:agenthorde/services/background_keep_alive.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/local_notification_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late _SeededSessions sessions;

  setUp(() async {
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
}
