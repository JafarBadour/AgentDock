import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/mcp_server.dart';
import 'package:agenthorde/data/models/skill.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/features/settings/mcp_edit_screen.dart';
import 'package:agenthorde/features/settings/skill_edit_screen.dart';
import 'package:agenthorde/services/mcp_deploy_service.dart';
import 'package:agenthorde/services/skill_deploy_service.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecordingMcpDeploy extends McpDeployService {
  _RecordingMcpDeploy(AppDatabase db)
      : super.withExec(db, (host, command) async => '');

  final removed = <String>[];
  bool fail = false;

  @override
  Future<McpHostLink> removeFromHost({
    required McpServer mcp,
    required Host host,
  }) async {
    removed.add(host.id);
    return McpHostLink(
      mcpId: mcp.id,
      hostId: host.id,
      enabled: false,
      installStatus:
          fail ? McpHostInstallStatus.failed : McpHostInstallStatus.removed,
      installDetail: fail ? 'ssh timed out' : 'Removed',
    );
  }
}

class _RecordingSkillDeploy extends SkillDeployService {
  _RecordingSkillDeploy(super.ssh, super.db);

  final removed = <String>[];

  @override
  Future<SkillHostLink> removeFromHost({
    required AgentSkill skill,
    required Host host,
  }) async {
    removed.add(host.id);
    return SkillHostLink(
      skillId: skill.id,
      hostId: host.id,
      enabled: false,
      installStatus: SkillHostInstallStatus.removed,
      installDetail: 'Removed',
      targets: const [],
    );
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
  final host = Host(
    id: 'h1',
    alias: 'Colibri',
    hostname: 'colibri.example',
    username: 'jafar',
    port: 22,
    createdAt: DateTime(2026),
  );

  setUp(() async {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    await db.upsertHost(host);
  });

  Widget app({
    required String location,
    required List<Override> overrides,
    required List<RouteBase> routes,
  }) =>
      ProviderScope(
        overrides: [appDatabaseProvider.overrideWithValue(db), ...overrides],
        child: MaterialApp.router(
          routerConfig: GoRouter(initialLocation: location, routes: routes),
        ),
      );

  testWidgets('deleting an MCP takes it off the hosts it is installed on', (
    tester,
  ) async {
    final mcp = McpServer(
      id: 'm1',
      name: 'veena',
      transport: McpTransport.http,
      url: 'https://mcp.example/sse',
      createdAt: DateTime(2026),
    );
    await db.upsertMcpServer(mcp);
    await db.upsertMcpHostLink(
      McpHostLink(
        mcpId: mcp.id,
        hostId: host.id,
        enabled: true,
        installStatus: McpHostInstallStatus.installed,
        installDetail: 'Updated ~/.claude.json',
        targets: const [McpClientTarget.claude],
      ),
    );
    final deploy = _RecordingMcpDeploy(db);

    _useTallViewport(tester);
    await tester.pumpWidget(
      app(
        location: '/settings/mcp/m1',
        overrides: [mcpDeployServiceProvider.overrideWithValue(deploy)],
        routes: [
          GoRoute(
            path: '/settings',
            builder: (_, _) => const Scaffold(body: Text('settings')),
            routes: [
              GoRoute(
                path: 'mcp/:mcpId',
                builder: (_, state) =>
                    McpEditScreen(mcpId: state.pathParameters['mcpId']),
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();

    expect(find.text('Delete veena?'), findsOneWidget);
    expect(find.textContaining('Colibri'), findsWidgets);

    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(deploy.removed, ['h1']);
    expect(await db.listMcpServers(), isEmpty);
  });

  testWidgets('a host that refuses the removal is named', (tester) async {
    final mcp = McpServer(
      id: 'm1',
      name: 'veena',
      transport: McpTransport.http,
      url: 'https://mcp.example/sse',
      createdAt: DateTime(2026),
    );
    await db.upsertMcpServer(mcp);
    await db.upsertMcpHostLink(
      McpHostLink(
        mcpId: mcp.id,
        hostId: host.id,
        enabled: true,
        installStatus: McpHostInstallStatus.installed,
        targets: const [McpClientTarget.claude],
      ),
    );
    final deploy = _RecordingMcpDeploy(db)..fail = true;

    _useTallViewport(tester);
    await tester.pumpWidget(
      app(
        location: '/settings/mcp/m1',
        overrides: [mcpDeployServiceProvider.overrideWithValue(deploy)],
        routes: [
          GoRoute(
            path: '/settings',
            builder: (_, _) => const Scaffold(body: Text('settings')),
            routes: [
              GoRoute(
                path: 'mcp/:mcpId',
                builder: (_, state) =>
                    McpEditScreen(mcpId: state.pathParameters['mcpId']),
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pump();

    expect(find.textContaining('still installed on'), findsWidgets);
  });

  testWidgets('deleting a skill removes the folder from its hosts', (
    tester,
  ) async {
    final skill = AgentSkill(
      id: 's1',
      name: 'code-review',
      description: 'Reviews PRs.',
      bodyMarkdown: '# Code review',
      createdAt: DateTime(2026),
    );
    await db.upsertSkill(skill);
    await db.upsertSkillHostLink(
      SkillHostLink(
        skillId: skill.id,
        hostId: host.id,
        enabled: true,
        installStatus: SkillHostInstallStatus.installed,
        installDetail: 'Wrote ~/.claude/skills/code-review',
        targets: const [SkillClientTarget.claude],
      ),
    );
    final store = SecureStore();
    final deploy = _RecordingSkillDeploy(SshService(store, db), db);

    _useTallViewport(tester);
    await tester.pumpWidget(
      app(
        location: '/settings/skills/s1',
        overrides: [skillDeployServiceProvider.overrideWithValue(deploy)],
        routes: [
          GoRoute(
            path: '/settings',
            builder: (_, _) => const Scaffold(body: Text('settings')),
            routes: [
              GoRoute(
                path: 'skills/:skillId',
                builder: (_, state) =>
                    SkillEditScreen(skillId: state.pathParameters['skillId']),
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete skill'));
    await tester.pumpAndSettle();

    expect(find.text('Delete code-review?'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(deploy.removed, ['h1']);
    expect(await db.listSkills(), isEmpty);
  });

  testWidgets('the skill name keeps the space as a hyphen', (tester) async {
    _useTallViewport(tester);
    await tester.pumpWidget(
      app(
        location: '/settings/skills/new',
        overrides: [],
        routes: [
          GoRoute(
            path: '/settings',
            builder: (_, _) => const Scaffold(body: Text('settings')),
            routes: [
              GoRoute(
                path: 'skills/new',
                builder: (_, _) => const SkillEditScreen(),
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Name'),
      'Code Review',
    );
    await tester.pump();

    final field = tester.widget<TextField>(
      find.widgetWithText(TextField, 'Name'),
    );
    expect(field.controller!.text, 'code-review');
  });
}
