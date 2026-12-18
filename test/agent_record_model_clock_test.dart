// The model used to be arbitrated by `updated_at`, which every ADSM status
// tick bumps: the device posting the most churn won, so opening a chat on a
// second phone replaced the model just picked on the first.
import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/archon_brief.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/services/agentdock_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Chat chat({
  String? modelId,
  DateTime? modelUpdatedAt,
  required DateTime updatedAt,
}) => Chat(
  id: 'c1',
  repoId: 'r1',
  title: 'Agent',
  provider: AgentProvider.claude,
  modelId: modelId,
  modelUpdatedAt: modelUpdatedAt,
  createdAt: DateTime(2026, 1, 1),
  updatedAt: updatedAt,
);

AgentDockRecord record({
  String? modelId,
  DateTime? modelUpdatedAt,
  required DateTime updatedAt,
}) => AgentDockRecord(
  id: 'c1',
  title: 'Agent',
  provider: 'claude',
  repoPath: '/srv/app',
  repoName: 'app',
  status: 'idle',
  modelId: modelId,
  modelUpdatedAt: modelUpdatedAt,
  createdAt: DateTime(2026, 1, 1),
  updatedAt: updatedAt,
);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('status churn alone cannot replace the model', () {
    final local = chat(
      modelId: 'opus-5',
      modelUpdatedAt: DateTime(2026, 12, 18, 12),
      updatedAt: DateTime(2026, 12, 18, 12),
    );
    // The other device is "newer" only because it keeps posting status.
    final remote = record(
      modelId: 'sonnet-4',
      modelUpdatedAt: DateTime(2026, 12, 18, 9),
      updatedAt: DateTime(2026, 12, 18, 13),
    );

    expect(AgentDockRecord.mergedModelId(local, remote), 'opus-5');
    expect(
      AgentDockRecord.mergeSessionState(local, remote).modelId,
      'opus-5',
    );
  });

  test('a genuinely newer pick on another device wins', () {
    final local = chat(
      modelId: 'opus-5',
      modelUpdatedAt: DateTime(2026, 12, 18, 9),
      updatedAt: DateTime(2026, 12, 18, 13),
    );
    final remote = record(
      modelId: 'sonnet-4',
      modelUpdatedAt: DateTime(2026, 12, 18, 12),
      updatedAt: DateTime(2026, 12, 18, 9),
    );

    final merged = AgentDockRecord.mergeSessionState(local, remote);
    expect(merged.modelId, 'sonnet-4');
    expect(merged.modelUpdatedAt, DateTime(2026, 12, 18, 12));
  });

  test('an un-clocked host record cannot undo a local pick', () {
    final local = chat(
      modelId: 'opus-5',
      modelUpdatedAt: DateTime(2026, 12, 18, 12),
      updatedAt: DateTime(2026, 12, 18, 12),
    );
    final remote = record(
      modelId: 'sonnet-4',
      updatedAt: DateTime(2026, 12, 18, 13),
    );

    expect(AgentDockRecord.mergedModelId(local, remote), 'opus-5');
  });

  test('a model only the host knows is still adopted', () {
    final local = chat(updatedAt: DateTime(2026, 12, 18, 13));
    final remote = record(
      modelId: 'sonnet-4',
      updatedAt: DateTime(2026, 12, 18, 9),
    );

    expect(AgentDockRecord.mergedModelId(local, remote), 'sonnet-4');
  });

  test('the record carries the Archon brief to the host', () async {
    // Archon's host-side manager reads these keys; the names are contract.
    final json = AgentDockRecord.fromChat(
      chat(updatedAt: DateTime(2026, 12, 18, 12)),
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'app',
        remotePath: '/srv/app',
        createdAt: DateTime(2026, 1, 1),
      ),
      archon: ArchonBrief(
        chatId: 'c1',
        enabled: true,
        goal: 'get CI green',
        note: 'was red on main',
        updatedAt: DateTime(2026, 12, 18, 11),
      ),
    ).toJson();

    expect(json['archon_managed'], isTrue);
    expect(json['archon_goal'], 'get CI green');
    expect(json['archon_note'], 'was red on main');

    final back = AgentDockRecord.fromJson(Map<String, dynamic>.from(json));
    expect(back.archonManaged, isTrue);
    expect(back.archonGoal, 'get CI green');
    expect(back.archonNote, 'was red on main');
  });

  test('every published timestamp is UTC', () {
    final json = AgentDockRecord.fromChat(
      chat(
        modelId: 'opus-5',
        modelUpdatedAt: DateTime(2026, 12, 18, 12),
        updatedAt: DateTime(2026, 12, 18, 12),
      ).copyWith(lastReadAt: DateTime(2026, 12, 18, 11)),
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'app',
        remotePath: '/srv/app',
        createdAt: DateTime(2026, 1, 1),
      ),
    ).toJson();

    for (final key in const [
      'created_at',
      'updated_at',
      'last_read_at',
      'model_updated_at',
    ]) {
      expect(
        json[key],
        endsWith('Z'),
        reason: '$key must not be a naive local stamp',
      );
    }
  });

  test('the model clock round-trips through SQLite', () async {
    final db = AppDatabase(overridePath: inMemoryDatabasePath);
    addTearDown(() async => (await db.database).close());
    await db.upsertHost(
      Host(
        id: 'h1',
        alias: 'box',
        hostname: 'box.example',
        username: 'u',
        createdAt: DateTime.now(),
      ),
    );
    await db.upsertRepo(
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'app',
        remotePath: '/srv/app',
        createdAt: DateTime.now(),
      ),
    );
    final picked = DateTime(2026, 12, 18, 12);
    await db.upsertChat(
      chat(
        modelId: 'opus-5',
        modelUpdatedAt: picked,
        updatedAt: DateTime(2026, 12, 18, 12),
      ),
    );

    expect((await db.getChat('c1'))!.modelUpdatedAt, picked);
  });
}
