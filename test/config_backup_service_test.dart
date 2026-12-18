// Re-importing your own `.ag` backup used to blank every MCP env value:
// export scrubs secrets to '' and import wrote those blanks back, so the next
// host toggle deployed an empty env. Import was also row-by-row, so the first
// foreign-key failure (the deliberately skipped local-host row's links) left
// half a config applied.
import 'dart:convert';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/mcp_server.dart';
import 'package:agenthorde/services/config_backup_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late ConfigBackupService service;

  setUp(() {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    service = ConfigBackupService(db);
  });

  tearDown(() async => (await db.database).close());

  Future<void> seedHost() => db.upsertHost(
    Host(
      id: 'h1',
      alias: 'box',
      hostname: 'box.example',
      username: 'u',
      createdAt: DateTime.now(),
    ),
  );

  test('mergeEnv keeps the local value when the export blanked it', () {
    expect(
      ConfigBackupService.mergeEnv(
        local: {'API_KEY': 'sk-live', 'KEEP': 'yes'},
        incoming: {'API_KEY': '', 'ADDED': 'new'},
      ),
      {'API_KEY': 'sk-live', 'KEEP': 'yes', 'ADDED': 'new'},
    );
  });

  test('mergeEnv lets a real incoming value win', () {
    expect(
      ConfigBackupService.mergeEnv(
        local: {'API_KEY': 'old'},
        incoming: {'API_KEY': 'rotated'},
      ),
      {'API_KEY': 'rotated'},
    );
  });

  test('a round-trip through export does not blank a stored token', () async {
    await seedHost();
    await db.upsertMcpServer(
      McpServer(
        id: 'm1',
        name: 'search',
        transport: McpTransport.stdio,
        command: 'npx',
        env: const {'API_KEY': 'sk-live'},
        createdAt: DateTime.now(),
      ),
    );

    final exported = await service.buildExportMap();
    final exportedEnv =
        (exported['mcpServers'] as List).single as Map<String, Object?>;
    expect(
      exportedEnv['env_json'],
      '{"API_KEY":""}',
      reason: 'a backup file must never carry the secret',
    );

    await service.importFromJson(_json(exported));

    expect((await db.getMcpServer('m1'))!.env, {'API_KEY': 'sk-live'});
  });

  test('links to a host this device will not have are counted as skipped',
      () async {
    final result = await service.importFromJson('''
{
  "format": "agent-dock",
  "version": 1,
  "hosts": [],
  "mcpHostLinks": [
    {"mcp_id": "m1", "host_id": "this-computer", "enabled": 1,
     "install_status": "pending"}
  ]
}
''');

    expect(result.mcpHostLinks, 0);
    expect(result.skipped, 1);
    expect(result.summary, contains('skipped 1 entry'));
  });

  test('a malformed row is skipped instead of aborting the import', () async {
    final result = await service.importFromJson('''
{
  "format": "agent-dock",
  "hosts": [
    {"id": "h1", "alias": "box", "hostname": "box.example", "username": "u",
     "port": 22, "sort_order": 0, "created_at": "2026-01-01T10:00:00.000Z"},
    {"id": "h2", "alias": "no-created-at"}
  ]
}
''');

    expect(result.hosts, 1);
    expect(result.skipped, 1);
    expect((await db.listHosts()).map((h) => h.id), ['h1']);
  });

  test('an unknown format is rejected before anything is written', () async {
    await expectLater(
      service.importFromJson('{"format": "something-else", "hosts": []}'),
      throwsA(isA<FormatException>()),
    );
    expect(await db.listHosts(), isEmpty);
  });
}

String _json(Map<String, dynamic> map) => jsonEncode(map);
