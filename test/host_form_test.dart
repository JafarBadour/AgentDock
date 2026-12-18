import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/features/hosts/host_edit_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Never touches the keychain or the filesystem.
class _MemorySecureStore extends SecureStore {
  final Map<String, String> values = {};

  @override
  Future<bool> hasHostPassword(String hostId) async =>
      values.containsKey(hostId);

  @override
  Future<void> saveHostPassword(String hostId, String? password) async {
    if (password == null || password.isEmpty) {
      values.remove(hostId);
    } else {
      values[hostId] = password;
    }
  }

  @override
  Future<void> clearHostPassword(String hostId) async {
    values.remove(hostId);
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late _MemorySecureStore store;

  setUp(() {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    store = _MemorySecureStore();
  });

  Widget app(Widget child) => ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          secureStoreProvider.overrideWithValue(store),
        ],
        child: MaterialApp(home: child),
      );

  Future<Host> seedHostWithHistory() async {
    final host = Host(
      id: 'h1',
      alias: 'Colibri',
      hostname: 'colibri.example',
      username: 'jafar',
      port: 2255,
      createdAt: DateTime(2026),
    );
    await db.upsertHost(host);
    final repo = Repo(
      id: 'r1',
      hostId: host.id,
      name: 'work',
      remotePath: '/home/jafar/work',
      createdAt: DateTime(2026),
    );
    await db.upsertRepo(repo);
    final now = DateTime(2026);
    await db.upsertChat(
      Chat(
        id: 'c1',
        repoId: repo.id,
        title: 'Work',
        provider: AgentProvider.cursor,
        tmuxSession: 'adsm-c1',
        status: ChatStatus.idle,
        titleUpdatedAt: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
    return host;
  }

  testWidgets('a port outside 1-65535 is rejected instead of becoming 22', (
    tester,
  ) async {
    await tester.pumpWidget(app(const HostEditScreen()));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Hostname'),
      'box.example',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Username'),
      'jafar',
    );
    await tester.enterText(find.widgetWithText(TextFormField, 'Port'), '99999');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(find.text('Port must be between 1 and 65535.'), findsOneWidget);
    expect(await db.listHosts(), isEmpty);
  });

  testWidgets('the port field refuses non-digits', (tester) async {
    await tester.pumpWidget(app(const HostEditScreen()));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextFormField, 'Port'), '22abc');
    await tester.pump();

    expect(find.widgetWithText(TextFormField, '22'), findsOneWidget);
  });

  testWidgets('an empty hostname is named, not silently saved', (tester) async {
    await tester.pumpWidget(app(const HostEditScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(find.text('Hostname is required.'), findsOneWidget);
    expect(find.text('Username is required.'), findsOneWidget);
    expect(await db.listHosts(), isEmpty);
  });

  testWidgets('delete asks first and counts what it would wipe', (
    tester,
  ) async {
    final host = await seedHostWithHistory();
    await tester.pumpWidget(app(HostEditScreen(hostId: host.id)));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();

    expect(find.text('Delete Colibri?'), findsOneWidget);
    expect(find.textContaining('1 project'), findsOneWidget);
    expect(find.textContaining('1 agent chat'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();

    // Cancel keeps the host and its chats.
    expect(await db.listHosts(), hasLength(1));
    expect(await db.listRepos(hostId: host.id), hasLength(1));
  });

  testWidgets('confirming the dialog deletes the host', (tester) async {
    final host = await seedHostWithHistory();
    await tester.pumpWidget(app(HostEditScreen(hostId: host.id)));
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete host'));
    await tester.pumpAndSettle();

    expect(await db.listHosts(), isEmpty);
  });

  testWidgets('back on an edited form offers to keep editing', (tester) async {
    final host = await seedHostWithHistory();
    await tester.pumpWidget(
      app(
        Navigator(
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => HostEditScreen(hostId: host.id),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, 'Hostname'),
      'typo.example',
    );
    await tester.pumpAndSettle();

    final popped = await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(popped, isTrue);
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Keep editing'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextFormField, 'typo.example'), findsOneWidget);
  });
}
