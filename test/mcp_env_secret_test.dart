// MCP `env` is where API tokens live, and `mcp_servers.env_json` sits
// unencrypted in ~/Documents/agentic_phone.db. The keys stay in SQLite; the
// values move to SecureStore. [McpServer.env] is unchanged for callers.
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/mcp_server.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// SecureStore with no platform behind it.
class _MemoryStore extends SecureStore {
  final values = <String, String>{};

  @override
  Future<void> saveMcpEnvValue(String mcpId, String envKey, String value) async {
    values[SecureStore.mcpEnvKey(mcpId, envKey)] = value;
  }

  @override
  Future<String?> readMcpEnvValue(String mcpId, String envKey) async =>
      values[SecureStore.mcpEnvKey(mcpId, envKey)];

  @override
  Future<void> deleteMcpEnvValue(String mcpId, String envKey) async {
    values.remove(SecureStore.mcpEnvKey(mcpId, envKey));
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late _MemoryStore secrets;

  setUp(() {
    secrets = _MemoryStore();
    db = AppDatabase(overridePath: inMemoryDatabasePath, secureStore: secrets);
  });

  tearDown(() async => (await db.database).close());

  McpServer server({Map<String, String> env = const {}}) => McpServer(
    id: 'm1',
    name: 'search',
    transport: McpTransport.stdio,
    command: 'npx',
    env: env,
    createdAt: DateTime.utc(2026, 1, 1),
  );

  Future<String?> envJson() async => (await (await db.database).query(
    'mcp_servers',
    columns: ['env_json'],
  )).single['env_json'] as String?;

  test('values leave SQLite and come back on read', () async {
    await db.upsertMcpServer(server(env: const {'API_KEY': 'sk-live'}));

    expect(
      await envJson(),
      '{"API_KEY":""}',
      reason: 'the key is still listed; the token is not',
    );
    expect(secrets.values.values, contains('sk-live'));
    // Callers see the whole map, unchanged.
    expect((await db.getMcpServer('m1'))!.env, {'API_KEY': 'sk-live'});
    expect((await db.listMcpServers()).single.env, {'API_KEY': 'sk-live'});
  });

  test('a blank incoming value never overwrites the stored secret', () async {
    await db.upsertMcpServer(server(env: const {'API_KEY': 'sk-live'}));
    // What a `.ag` import or a host probe hands back: keys only.
    await db.upsertMcpServer(server(env: const {'API_KEY': ''}));

    expect((await db.getMcpServer('m1'))!.env, {'API_KEY': 'sk-live'});
  });

  test('a removed key drops its secret', () async {
    await db.upsertMcpServer(
      server(env: const {'API_KEY': 'sk-live', 'REGION': 'eu'}),
    );
    await db.upsertMcpServer(server(env: const {'REGION': 'eu'}));

    expect(secrets.values.values, isNot(contains('sk-live')));
    expect((await db.getMcpServer('m1'))!.env, {'REGION': 'eu'});
  });

  test('deleting the server deletes its secrets', () async {
    await db.upsertMcpServer(server(env: const {'API_KEY': 'sk-live'}));
    await db.deleteMcpServer('m1');

    expect(secrets.values, isEmpty);
  });

  test('a legacy plaintext row is migrated on first read', () async {
    final raw = await db.database;
    await raw.insert('mcp_servers', {
      'id': 'm1',
      'name': 'search',
      'transport': 'stdio',
      'command': 'npx',
      'args_json': '[]',
      'env_json': '{"API_KEY":"sk-old"}',
      'created_at': '2026-01-01T00:00:00.000Z',
    });

    expect((await db.getMcpServer('m1'))!.env, {'API_KEY': 'sk-old'});
    // The migration is fire-and-forget; let it land.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await envJson(), '{"API_KEY":""}');
    expect(secrets.values.values, contains('sk-old'));
  });
}
