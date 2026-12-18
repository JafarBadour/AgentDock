import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/models/scheduled_job.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/features/automations/device_time_zone.dart';
import 'package:agenthorde/features/automations/schedule_edit_screen.dart';
import 'package:agenthorde/services/agentdock_service.dart';
import 'package:agenthorde/services/schedule_runner.dart';
import 'package:agenthorde/services/schedule_sync_service.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Never pushes the agent record over SSH.
class _QuietDock extends AgentDockService {
  _QuietDock(super.ssh, super.db);

  @override
  Future<void> pushChatById(String chatId) async {}
}

/// Stands in for the host: either refuses the job or accepts it.
class _ScriptedSync extends ScheduleSyncService {
  _ScriptedSync({
    required super.db,
    required super.ssh,
    required super.secureStore,
    required super.dock,
    this.failure,
  });

  final Object? failure;
  final List<Map<String, dynamic>> pushed = [];

  @override
  Future<ScheduledJob?> upsertToHost(ScheduledJob job) async {
    pushed.add(job.toHostJson());
    if (failure != null) throw failure!;
    return job;
  }
}

/// A viewport tall enough to lay out the whole form, so taps land and the
/// error text is really in the tree rather than scrolled out of it.
void _useTallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1200, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    // No isolate: a widget test's fake clock never lets the isolate-backed
    // factory's futures complete, so every pumpAndSettle times out.
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  late AppDatabase db;
  late SecureStore store;
  late SshService ssh;
  late _QuietDock dock;

  setUp(() async {
    DeviceTimeZone.override = 'Europe/Amsterdam';
    ScheduledJob.deviceTimeZone = 'Europe/Amsterdam';
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    store = SecureStore();
    ssh = SshService(store, db);
    dock = _QuietDock(ssh, db);

    final now = DateTime(2026, 12, 18);
    await db.upsertHost(
      Host(
        id: 'h1',
        alias: 'Colibri',
        hostname: 'colibri.example',
        username: 'jafar',
        port: 22,
        createdAt: now,
      ),
    );
    await db.upsertRepo(
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'work',
        remotePath: '/home/jafar/work',
        createdAt: now,
      ),
    );
    await db.upsertChat(
      Chat(
        id: 'c1',
        repoId: 'r1',
        title: 'Work',
        provider: AgentProvider.cursor,
        tmuxSession: 'adsm-c1',
        status: ChatStatus.idle,
        titleUpdatedAt: now,
        createdAt: now,
        updatedAt: now,
      ),
    );
  });

  ScheduledJob dailyJob() {
    final now = DateTime(2026, 12, 18);
    return ScheduledJob(
      id: 'j1',
      number: 1,
      title: 'Morning sweep',
      chatId: 'c1',
      prompt: 'check the queue',
      kind: ScheduleKind.daily,
      hour: 9,
      minute: 0,
      nextRunAt: now.add(const Duration(hours: 12)),
      createdAt: now,
      updatedAt: now,
    );
  }

  ScheduleRunner runner(_ScriptedSync sync) =>
      ScheduleRunner(db: db, sync: sync, dock: dock);

  test('a daily job is pushed with the device IANA zone', () async {
    final sync = _ScriptedSync(
      db: db,
      ssh: ssh,
      secureStore: store,
      dock: dock,
    );
    final result = await runner(sync).saveJob(dailyJob());

    expect(result.syncedToHost, isTrue);
    expect(sync.pushed.single['timeZone'], 'Europe/Amsterdam');
  });

  test('a refused host upsert is reported, not swallowed', () async {
    final sync = _ScriptedSync(
      db: db,
      ssh: ssh,
      secureStore: store,
      dock: dock,
      failure: Exception('daemon is down'),
    );

    final result = await runner(sync).saveJob(dailyJob());

    expect(result.syncedToHost, isFalse);
    expect('${result.error}', contains('daemon is down'));
    // The row has to say the host does not have it — schedules only fire there.
    final stored = await db.getScheduledJob('j1');
    expect(stored?.lastError, kScheduleHostSyncPending);
  });

  test('clockLabel names the zone the host will use', () {
    expect(dailyJob().clockLabel, '09:00 Europe/Amsterdam');
    expect(
      dailyJob().scheduleSummary,
      'Daily at 09:00 Europe/Amsterdam',
    );
  });

  testWidgets('the editor shows the zone and surfaces a host failure', (
    tester,
  ) async {
    final sync = _ScriptedSync(
      db: db,
      ssh: ssh,
      secureStore: store,
      dock: dock,
      failure: Exception('daemon is down'),
    );
    _useTallViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          secureStoreProvider.overrideWithValue(store),
          scheduleRunnerProvider.overrideWithValue(runner(sync)),
        ],
        child: MaterialApp.router(
          routerConfig: GoRouter(
            initialLocation: '/archon/schedule/new',
            routes: [
              GoRoute(
                path: '/archon',
                builder: (_, _) => const Scaffold(body: Text('archon')),
                routes: [
                  GoRoute(
                    path: 'schedule/new',
                    builder: (_, _) =>
                        const ScheduleEditScreen(initialChatId: 'c1'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('09:00 Europe/Amsterdam'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Prompt'),
      'check the queue',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Saved on this device'),
      findsOneWidget,
    );
  });
}
