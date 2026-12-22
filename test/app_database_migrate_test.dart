import 'dart:io';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('upgrade tolerates a schema already ahead of user_version', () async {
    // Seen on a Windows install: the file already carried every v20 column
    // and table, but PRAGMA user_version was left at 15. The plain
    // `ALTER TABLE ... ADD COLUMN targets_json` in the <16 step then threw
    // "duplicate column name" on every launch and the upgrade never landed.
    final dir = await Directory.systemTemp.createTemp('agentdock-migrate');
    final path = p.join(dir.path, 'stale.db');
    addTearDown(() => dir.delete(recursive: true));

    // Build the full current schema, then rewind the version stamp.
    final fresh = await AppDatabase(overridePath: path).database;
    await fresh.execute('PRAGMA user_version = 15');
    await fresh.close();

    final reopened = await AppDatabase(overridePath: path).database;
    final version = await reopened.rawQuery('PRAGMA user_version');
    expect(version.single.values.single, 27);

    final cols = await reopened.rawQuery('PRAGMA table_info(mcp_host_links)');
    expect(cols.where((c) => c['name'] == 'targets_json'), hasLength(1));

    // The <24 step adds this column; replaying it over a schema that already
    // has it must not throw "duplicate column name".
    final chatCols = await reopened.rawQuery('PRAGMA table_info(chats)');
    expect(
      chatCols.where((c) => c['name'] == 'delivered_user_ids'),
      hasLength(1),
    );

    // Re-running a migration over a schema that already has the table must
    // not fail — this rewind replays every step against a complete database.
    final archon = await reopened.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='archon_managed'",
    );
    expect(archon, hasLength(1));
    await reopened.close();
  });

  test('a v1 database upgrades through every step', () async {
    final dir = await Directory.systemTemp.createTemp('agentdock-v1');
    final path = p.join(dir.path, 'v1.db');
    addTearDown(() => dir.delete(recursive: true));

    // The original shipping schema: four tables, no sort_order, no MCP.
    final v1 = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute(
            'CREATE TABLE hosts (id TEXT PRIMARY KEY NOT NULL, alias TEXT NOT '
            'NULL, hostname TEXT NOT NULL, username TEXT NOT NULL, port '
            'INTEGER NOT NULL, created_at TEXT NOT NULL)',
          );
          await db.execute(
            'CREATE TABLE repos (id TEXT PRIMARY KEY NOT NULL, host_id TEXT '
            'NOT NULL, name TEXT NOT NULL, remote_path TEXT NOT NULL, '
            'created_at TEXT NOT NULL)',
          );
          await db.execute(
            'CREATE TABLE chats (id TEXT PRIMARY KEY NOT NULL, repo_id TEXT '
            'NOT NULL, title TEXT NOT NULL, provider TEXT NOT NULL, '
            'tmux_session TEXT, status TEXT NOT NULL, created_at TEXT NOT '
            'NULL, updated_at TEXT NOT NULL)',
          );
          await db.execute(
            'CREATE TABLE messages (id TEXT PRIMARY KEY NOT NULL, chat_id TEXT '
            'NOT NULL, role TEXT NOT NULL, content TEXT NOT NULL, created_at '
            'TEXT NOT NULL)',
          );
        },
      ),
    );
    await v1.insert('hosts', {
      'id': 'h1',
      'alias': 'box',
      'hostname': 'box.example',
      'username': 'u',
      'port': 22,
      'created_at': '2026-01-01T10:00:00.000',
    });
    await v1.insert('repos', {
      'id': 'r1',
      'host_id': 'h1',
      'name': 'app',
      'remote_path': '/srv/app',
      'created_at': '2026-01-01T10:00:00.000',
    });
    await v1.insert('chats', {
      'id': 'c1',
      'repo_id': 'r1',
      'title': 'Agent',
      'provider': 'claude',
      'status': 'idle',
      'created_at': '2026-01-01T10:00:00.000',
      'updated_at': '2026-01-01T10:00:00.000',
    });
    await v1.insert('messages', {
      'id': 'm1',
      'chat_id': 'c1',
      'role': 'user',
      'content': 'hello',
      'created_at': '2026-01-01T10:00:00.000',
    });
    await v1.close();

    final upgraded = await AppDatabase(overridePath: path).database;
    expect(
      (await upgraded.rawQuery('PRAGMA user_version')).single.values.single,
      27,
    );
    // The user's rows survived every step.
    expect(await upgraded.query('messages'), hasLength(1));
    final chat = (await upgraded.query('chats')).single;
    expect(chat['title'], 'Agent');
    // …and every column the current schema expects now exists.
    final chatCols = {
      for (final c in await upgraded.rawQuery('PRAGMA table_info(chats)'))
        '${c['name']}',
    };
    expect(
      chatCols,
      containsAll(<String>[
        'sort_order',
        'journal_offset',
        'model_id',
        'last_read_at',
        'outbound_queue',
        'last_auto_number',
        'lines_added',
        'code_delta_day',
        'title_updated_at',
        'model_updated_at',
        'delivered_user_ids',
      ]),
    );
    await upgraded.close();
  });

  test('a downgrade keeps the file and the re-upgrade replays cleanly',
      () async {
    // What a `.prev` rollback does: a newer build stamps a higher
    // user_version, the older build opens it and sqflite re-stamps down.
    final dir = await Directory.systemTemp.createTemp('agentdock-downgrade');
    final path = p.join(dir.path, 'down.db');
    addTearDown(() => dir.delete(recursive: true));

    final fresh = await AppDatabase(overridePath: path).database;
    await fresh.insert('hosts', {
      'id': 'h1',
      'alias': 'box',
      'hostname': 'box.example',
      'username': 'u',
      'port': 22,
      'sort_order': 0,
      'created_at': '2026-01-01T10:00:00.000Z',
    });
    await fresh.execute('PRAGMA user_version = 99');
    await fresh.close();

    // sqflite's default onDowngrade deletes the database outright.
    final downgraded = await AppDatabase(overridePath: path).database;
    expect(
      await downgraded.query('hosts'),
      hasLength(1),
      reason: 'a rollback must not wipe the user\'s hosts',
    );
    // Rewind again: every step must survive being replayed over a complete
    // schema, which is what makes the no-op downgrade safe.
    await downgraded.execute('PRAGMA user_version = 1');
    await downgraded.close();

    final replayed = await AppDatabase(overridePath: path).database;
    expect(
      (await replayed.rawQuery('PRAGMA user_version')).single.values.single,
      27,
    );
    expect(await replayed.query('hosts'), hasLength(1));
    await replayed.close();
  });

  test('v25 rewrites naive stamps to UTC and leaves Z rows alone', () async {
    final dir = await Directory.systemTemp.createTemp('agentdock-utc');
    final path = p.join(dir.path, 'utc.db');
    addTearDown(() => dir.delete(recursive: true));

    final db = await AppDatabase(overridePath: path).database;
    await db.insert('hosts', {
      'id': 'h1',
      'alias': 'box',
      'hostname': 'box.example',
      'username': 'u',
      'port': 22,
      'sort_order': 0,
      'created_at': '2026-01-01T10:00:00.000',
    });
    await db.insert('repos', {
      'id': 'r1',
      'host_id': 'h1',
      'name': 'app',
      'remote_path': '/srv/app',
      'sort_order': 0,
      'created_at': '2026-01-01T10:00:00.000',
    });
    await db.insert('chats', {
      'id': 'c1',
      'repo_id': 'r1',
      'title': 'Agent',
      'provider': 'claude',
      'status': 'idle',
      'sort_order': 0,
      'created_at': '2026-01-01T09:00:00.000',
      // The mix the Agents list could not sort: a naive local stamp next to
      // host-written `Z` rows, compared as text.
      'updated_at': '2026-01-01T10:00:00.000',
      'last_read_at': '2026-01-01T08:00:00.000Z',
    });
    for (final row in const [
      ['m-naive', '2026-01-01T10:00:00.000'],
      ['m-utc', '2026-01-01T10:00:00.000Z'],
      ['m-offset', '2026-01-01T10:00:00.000+02:00'],
      ['m-garbage', 'not a date'],
    ]) {
      await db.insert('messages', {
        'id': row[0],
        'chat_id': 'c1',
        'role': 'assistant',
        'content': 'x',
        'created_at': row[1],
      });
    }

    // Pin the offset so the assertion does not depend on the test machine.
    await AppDatabase.normalizeNaiveTimestamps(
      db,
      offset: const Duration(hours: 2),
    );

    final stamps = {
      for (final row in await db.query('messages'))
        row['id']! as String: row['created_at'],
    };
    expect(stamps['m-naive'], '2026-01-01T08:00:00.000Z');
    expect(stamps['m-utc'], '2026-01-01T10:00:00.000Z', reason: 'already UTC');
    expect(
      stamps['m-offset'],
      '2026-01-01T10:00:00.000+02:00',
      reason: 'an explicit offset already says what it means',
    );
    expect(
      stamps['m-garbage'],
      'not a date',
      reason: 'strftime would return NULL and erase the column',
    );

    final chat = (await db.query('chats')).single;
    expect(chat['created_at'], '2026-01-01T07:00:00.000Z');
    expect(chat['updated_at'], '2026-01-01T08:00:00.000Z');
    expect(chat['last_read_at'], '2026-01-01T08:00:00.000Z');
    expect((await db.query('hosts')).single['created_at'],
        '2026-01-01T08:00:00.000Z');

    // Re-runnable: nothing moves on a second pass.
    await AppDatabase.normalizeNaiveTimestamps(
      db,
      offset: const Duration(hours: 2),
    );
    expect((await db.query('chats')).single['updated_at'],
        '2026-01-01T08:00:00.000Z');
    await db.close();
  });

  test('v27 adds the browser tables and cascades them from the host', () async {
    final dir = await Directory.systemTemp.createTemp('agentdock-v27');
    final path = p.join(dir.path, 'v27.db');
    addTearDown(() => dir.delete(recursive: true));

    final db = AppDatabase(overridePath: path);
    final raw = await db.database;
    await raw.insert('hosts', {
      'id': 'h1',
      'alias': 'box',
      'hostname': 'box.example',
      'username': 'u',
      'port': 22,
      'sort_order': 0,
      'created_at': '2026-01-01T10:00:00.000Z',
    });

    final browser = await db.createBrowser(hostId: 'h1', title: 'Docs');
    await db.recordBrowserVisit(
      hostId: 'h1',
      url: 'https://example.com/a',
      title: 'A',
    );
    expect(await db.listBrowsers(hostId: 'h1'), hasLength(1));
    expect(await db.listBrowserHistory('h1'), hasLength(1));

    // Both tables hang off the host; deleting it must not leave orphans
    // pointing at a machine the user removed.
    await db.deleteHost('h1');
    expect(await db.listBrowsers(), isEmpty);
    expect(await db.listBrowserHistory('h1'), isEmpty);
    expect(await db.getBrowser(browser.id), isNull);
    await raw.close();
  });

  test('history keeps one row per URL and folds a consecutive repeat',
      () async {
    final dir = await Directory.systemTemp.createTemp('agentdock-hist');
    final path = p.join(dir.path, 'hist.db');
    addTearDown(() => dir.delete(recursive: true));

    final db = AppDatabase(overridePath: path);
    final raw = await db.database;
    await raw.insert('hosts', {
      'id': 'h1',
      'alias': 'box',
      'hostname': 'box.example',
      'username': 'u',
      'port': 22,
      'sort_order': 0,
      'created_at': '2026-01-01T10:00:00.000Z',
    });

    await db.recordBrowserVisit(hostId: 'h1', url: 'https://a.test/');
    // A reload of the same page is not a second place the user has been.
    await db.recordBrowserVisit(
      hostId: 'h1',
      url: 'https://a.test/',
      title: 'A',
    );
    expect(await raw.query('browser_history'), hasLength(1));
    expect((await db.listBrowserHistory('h1')).single.title, 'A');

    await db.recordBrowserVisit(hostId: 'h1', url: 'https://b.test/');
    // Back to the first page — a new visit, but still one suggestion for it.
    await db.recordBrowserVisit(hostId: 'h1', url: 'https://a.test/');
    expect(await raw.query('browser_history'), hasLength(3));
    final all = await db.listBrowserHistory('h1');
    expect(all.map((v) => v.url), ['https://a.test/', 'https://b.test/']);

    final filtered = await db.listBrowserHistory('h1', query: 'b.te');
    expect(filtered.map((v) => v.url), ['https://b.test/']);
    await raw.close();
  });
}
