// On 2026-12-18 a host whose `agents/` read empty had every one of its local
// chats deleted, cascading to their messages. `pullAgents` returns `[]` without
// throwing for a bad `$HOME`, a cleaned directory, or a shell that died before
// the loop, and `_pruneDeletedLocals` reads "no remote record" as "deleted on
// another device". These tests pin the positive signal that now gates it.
import 'dart:convert';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/agent_provider.dart';
import 'package:agenthorde/data/models/chat.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/repo.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/services/agentdock_service.dart';
import 'package:agenthorde/services/ssh_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Serves the two scripts [AgentDockService] runs against `~/.agentdock`.
class _FakeSsh extends SshService {
  _FakeSsh(super.secureStore, super.db);

  /// Raw stdout for the `agents/` listing; null means the directory is absent
  /// (the script exits before printing its marker).
  String? agentsListing = '';

  /// Filenames `ls` returns for `deleted/`.
  List<String> tombstones = const [];

  final commands = <String>[];

  @override
  Future<String> remoteHomeDirectory(Host host) async => '/home/u';

  @override
  Future<String> exec(
    Host host,
    String command, {
    Duration timeout = const Duration(seconds: 12),
    List<int>? input,
  }) async {
    commands.add(command);
    if (command.contains('AGENTDOCK-LISTED')) return agentsListing ?? '';
    if (command.contains('/deleted')) return tombstones.join('\n');
    return '';
  }
}

String _record(
  String id, {
  String repoPath = '/srv/app',
  String updatedAt = '2026-12-01T10:00:00.000Z',
}) => jsonEncode({
  'id': id,
  'title': id,
  'provider': 'claude',
  'repo_path': repoPath,
  'repo_name': 'app',
  'status': 'idle',
  'created_at': '2026-11-01T10:00:00.000Z',
  'updated_at': updatedAt,
});

/// What the remote script prints for [bodies] JSON files.
String _listing(List<String> bodies) {
  final buf = StringBuffer('===AGENTDOCK-LISTED===\n');
  for (final body in bodies) {
    buf.writeln('===AGENTDOCK===');
    buf.writeln(body);
  }
  return buf.toString();
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  late _FakeSsh ssh;
  late AgentDockService dock;
  late Host host;

  setUp(() async {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    ssh = _FakeSsh(SecureStore(), db);
    dock = AgentDockService(ssh, db);
    host = Host(
      id: 'h1',
      alias: 'box',
      hostname: 'box.example',
      username: 'u',
      createdAt: DateTime.now(),
    );
    await db.upsertHost(host);
    await db.upsertRepo(
      Repo(
        id: 'r1',
        hostId: 'h1',
        name: 'app',
        remotePath: '/srv/app',
        createdAt: DateTime.now(),
      ),
    );
  });

  tearDown(() async => (await db.database).close());

  /// A chat old enough that the grace window for unpushed creates has passed.
  Future<void> seedChat(String id) async {
    final old = DateTime.now().subtract(const Duration(hours: 3));
    await db.upsertChat(
      Chat(
        id: id,
        repoId: 'r1',
        title: id,
        provider: AgentProvider.claude,
        createdAt: old,
        updatedAt: old,
      ),
    );
  }

  test('an empty agents directory never prunes local chats', () async {
    await seedChat('c1');
    ssh.agentsListing = _listing(const []);

    await dock.syncHostCatalog(host, probes: false);

    expect(await db.getChat('c1'), isNotNull);
  });

  test('a missing agents directory never prunes local chats', () async {
    await seedChat('c1');
    // The script exits before echoing its marker.
    ssh.agentsListing = null;

    await dock.syncHostCatalog(host, probes: false);

    expect(await db.getChat('c1'), isNotNull);
  });

  test('a record that will not parse holds the whole prune back', () async {
    await seedChat('c1');
    ssh.agentsListing = _listing([_record('c2'), '{ not json']);

    await dock.syncHostCatalog(host, probes: false);

    expect(
      await db.getChat('c1'),
      isNotNull,
      reason: 'a partial read is not evidence that c1 was deleted',
    );
  });

  test('a record with no repo_path is skipped, not reaped', () async {
    await seedChat('c1');
    await seedChat('c2');
    // c1 has a record but it is unusable; c2's is fine.
    ssh.agentsListing = _listing([
      _record('c1', repoPath: ''),
      _record('c2'),
    ]);

    await dock.syncHostCatalog(host, probes: false);

    expect(
      await db.getChat('c1'),
      isNotNull,
      reason: 'the host still has a record for c1',
    );
    expect(await db.getChat('c2'), isNotNull);
  });

  test('a good listing still prunes a chat the host no longer has', () async {
    await seedChat('c1');
    await seedChat('gone');
    ssh.agentsListing = _listing([_record('c1')]);

    await dock.syncHostCatalog(host, probes: false);

    expect(await db.getChat('c1'), isNotNull);
    expect(await db.getChat('gone'), isNull);
  });

  test('a tombstone is honoured even when the listing is untrusted', () async {
    await seedChat('c1');
    ssh.agentsListing = null;
    ssh.tombstones = const ['c1.json'];

    await dock.syncHostCatalog(host, probes: false);

    expect(await db.getChat('c1'), isNull);
  });

  test('tombstones are read by filename and expired on the host', () async {
    ssh.tombstones = const ['a.json', 'b.json', 'notes.txt'];

    final ids = await dock.pullDeletedAgentIds(host);

    expect(ids, {'a', 'b'});
    expect(
      ssh.commands.where((c) => c.contains('-mtime +30 -delete')),
      isNotEmpty,
      reason: 'old tombstones must not accumulate forever',
    );
    expect(
      ssh.commands.where((c) => c.contains('/deleted') && c.contains('cat ')),
      isEmpty,
      reason: 'the id is the filename; bodies were never used',
    );
  });
}
