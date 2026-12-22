import 'dart:async';
import 'dart:convert';
import 'dart:math' show max, min;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/archon_brief.dart';
import '../models/browser.dart';
import '../models/browser_visit.dart';
import '../models/chat.dart';
import '../models/chat_message.dart';
import '../models/code_change_stats.dart';
import '../models/host.dart';
import '../models/inline_images.dart';
import '../models/iso_time.dart';
import '../models/mcp_server.dart';
import '../models/prompt_image.dart';
import '../models/remote_path.dart';
import '../models/repo.dart';
import '../models/scheduled_job.dart';
import '../models/skill.dart';
import '../secure/safe_log.dart';
import '../secure/secure_store.dart';
import '../../services/local_host_bootstrap.dart';
import '../../services/transcript_budget.dart';

/// Local metadata only — never stores secrets.
class AppDatabase {
  AppDatabase({this.overridePath, SecureStore? secureStore})
    : _secrets = secureStore ?? SecureStore();

  /// Explicit database location. Used by tests; production resolves the app
  /// documents directory instead.
  final String? overridePath;

  /// Where MCP `env` *values* live — see [_loadEnvValues].
  final SecureStore _secrets;

  Database? _db;
  Future<Database>? _opening;

  Future<Database> get database async {
    if (_db != null) return _db!;
    // Several providers start together on the first frame. Without memoizing
    // the in-flight open, each caller can race through `_db == null` and open
    // the same SQLite file independently (including concurrent migrations).
    // Besides lock contention, result decoding from those duplicate opens can
    // starve Flutter's UI isolate.
    final opening = _opening ??= _open();
    try {
      final db = await opening;
      _db = db;
      unawaited(_runDeferredMaintenance(db));
      return db;
    } catch (_) {
      if (identical(_opening, opening)) _opening = null;
      rethrow;
    }
  }

  Future<Database> _open() async {
    final path =
        overridePath ??
        p.join(
          (await getApplicationDocumentsDirectory()).path,
          'agentic_phone.db',
        );
    return openDatabase(
      path,
      version: 27,
      // Tests open ':memory:' per AppDatabase and expect their own database.
      // Shared, they could only pass while upserting a chat wiped its
      // messages — see [_upsertInPlace].
      singleInstance: path != inMemoryDatabasePath,
      onConfigure: (db) async {
        await db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: (db, version) async {
        await db.execute('''
CREATE TABLE hosts (
  id TEXT PRIMARY KEY NOT NULL,
  alias TEXT NOT NULL,
  hostname TEXT NOT NULL,
  username TEXT NOT NULL,
  port INTEGER NOT NULL,
  jump_host_id TEXT,
  sort_order INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  FOREIGN KEY (jump_host_id) REFERENCES hosts (id) ON DELETE SET NULL
)''');
        await db.execute('''
CREATE TABLE repos (
  id TEXT PRIMARY KEY NOT NULL,
  host_id TEXT NOT NULL,
  name TEXT NOT NULL,
  remote_path TEXT NOT NULL,
  sort_order INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  FOREIGN KEY (host_id) REFERENCES hosts (id) ON DELETE CASCADE
)''');
        await db.execute('''
CREATE TABLE chats (
  id TEXT PRIMARY KEY NOT NULL,
  repo_id TEXT NOT NULL,
  title TEXT NOT NULL,
  provider TEXT NOT NULL,
  tmux_session TEXT,
  acp_session_id TEXT,
  journal_offset INTEGER NOT NULL DEFAULT 0,
  model_id TEXT,
  last_read_at TEXT,
  last_auto_number INTEGER,
  lines_added INTEGER NOT NULL DEFAULT 0,
  lines_removed INTEGER NOT NULL DEFAULT 0,
  files_changed INTEGER NOT NULL DEFAULT 0,
  code_delta_day TEXT,
  outbound_queue TEXT,
  delivered_user_ids TEXT,
  status TEXT NOT NULL,
  sort_order INTEGER NOT NULL DEFAULT 0,
  title_updated_at TEXT,
  model_updated_at TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (repo_id) REFERENCES repos (id) ON DELETE CASCADE
)''');
        await db.execute('''
CREATE TABLE messages (
  id TEXT PRIMARY KEY NOT NULL,
  chat_id TEXT NOT NULL,
  role TEXT NOT NULL,
  content TEXT NOT NULL,
  created_at TEXT NOT NULL,
  FOREIGN KEY (chat_id) REFERENCES chats (id) ON DELETE CASCADE
)''');
        await db.execute('CREATE INDEX idx_repos_host ON repos(host_id)');
        await db.execute('CREATE INDEX idx_chats_repo ON chats(repo_id)');
        await db.execute('CREATE INDEX idx_messages_chat ON messages(chat_id)');
        await db.execute(
          'CREATE INDEX idx_messages_chat_created '
          'ON messages(chat_id, created_at DESC)',
        );
        await db.execute(
          'CREATE INDEX idx_messages_unread '
          'ON messages(role, chat_id, created_at)',
        );
        await _createMcpTables(db);
        await _createSkillTables(db);
        await _createScheduledJobsTable(db);
        await _createArchonTables(db);
        await _createBrowserTables(db);
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_mcp_servers_name_unique '
          'ON mcp_servers(name COLLATE NOCASE)',
        );
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_skills_name_unique '
          'ON skills(name COLLATE NOCASE)',
        );
      },
      // sqflite re-stamps `user_version` down to [version] after this runs, so
      // a `.prev` rollback followed by an update replays every step above
      // against a schema that already has those columns. Keeping the file (and
      // never deleting it, which is sqflite's default) is only safe because
      // every step is idempotent — ADD COLUMN goes through
      // [_addColumnIfMissing], CREATE through `IF NOT EXISTS`, and the data
      // steps are re-runnable UPDATEs. Before that, re-upgrading threw
      // "duplicate column name" on every launch and the app never opened.
      onDowngrade: (db, oldVersion, newVersion) async {},
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _addColumnIfMissing(
            db,
            table: 'hosts',
            column: 'jump_host_id',
            sql: 'ALTER TABLE hosts ADD COLUMN jump_host_id TEXT',
          );
        }
        if (oldVersion < 3) {
          await _createMcpTables(db);
        }
        if (oldVersion < 4) {
          await _addSortOrderColumns(db);
        }
        if (oldVersion < 5) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'journal_offset',
            sql:
                'ALTER TABLE chats ADD COLUMN journal_offset INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (oldVersion < 6) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'model_id',
            sql: 'ALTER TABLE chats ADD COLUMN model_id TEXT',
          );
        }
        if (oldVersion < 7) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'last_read_at',
            sql: 'ALTER TABLE chats ADD COLUMN last_read_at TEXT',
          );
          // Treat everything that already exists as seen, otherwise every old
          // chat would light up unread on first launch after the update.
          await db.execute(
            'UPDATE chats SET last_read_at = updated_at '
            'WHERE last_read_at IS NULL',
          );
        }
        if (oldVersion < 8) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'outbound_queue',
            sql: 'ALTER TABLE chats ADD COLUMN outbound_queue TEXT',
          );
        }
        if (oldVersion < 9) {
          await _createScheduledJobsTable(db);
        }
        if (oldVersion < 10) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'last_auto_number',
            sql: 'ALTER TABLE chats ADD COLUMN last_auto_number INTEGER',
          );
          await _ensureScheduledJobNumbers(db);
        }
        if (oldVersion < 11) {
          await _addScheduledJobHostFields(db);
        }
        if (oldVersion < 12) {
          for (final column in const [
            'lines_added',
            'lines_removed',
            'files_changed',
          ]) {
            await _addColumnIfMissing(
              db,
              table: 'chats',
              column: column,
              sql:
                  'ALTER TABLE chats ADD COLUMN $column INTEGER NOT NULL DEFAULT 0',
            );
          }
        }
        if (oldVersion < 13) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'code_delta_day',
            sql: 'ALTER TABLE chats ADD COLUMN code_delta_day TEXT',
          );
          final today = codeDeltaLocalDayKey();
          await db.update(
            'chats',
            {'code_delta_day': today},
            where:
                'code_delta_day IS NULL AND (lines_added > 0 OR lines_removed > 0 OR files_changed > 0)',
          );
        }
        if (oldVersion < 14) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'title_updated_at',
            sql: 'ALTER TABLE chats ADD COLUMN title_updated_at TEXT',
          );
          // Seed a title clock from the row's existing updated_at so renames
          // after this migrate can win against ADSM status bumps.
          await db.execute(
            'UPDATE chats SET title_updated_at = updated_at '
            'WHERE title_updated_at IS NULL',
          );
        }
        if (oldVersion < 15) {
          // Agents list sorts by updated_at = last user/assistant message.
          await db.execute('''
UPDATE chats
SET updated_at = (
  SELECT MAX(m.created_at) FROM messages m
  WHERE m.chat_id = chats.id
    AND m.role IN ('user', 'assistant')
)
WHERE EXISTS (
  SELECT 1 FROM messages m
  WHERE m.chat_id = chats.id
    AND m.role IN ('user', 'assistant')
)
AND (
  updated_at IS NULL
  OR updated_at < (
    SELECT MAX(m.created_at) FROM messages m
    WHERE m.chat_id = chats.id
      AND m.role IN ('user', 'assistant')
  )
)
''');
        }
        if (oldVersion < 16) {
          // Guarded: a DB whose schema already carries this column but whose
          // user_version stayed behind would otherwise fail every open with
          // "duplicate column name" and never reach the later steps.
          await _addColumnIfMissing(
            db,
            table: 'mcp_host_links',
            column: 'targets_json',
            sql: 'ALTER TABLE mcp_host_links ADD COLUMN targets_json TEXT',
          );
        }
        if (oldVersion < 17) {
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_messages_chat_created '
            'ON messages(chat_id, created_at DESC)',
          );
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_messages_unread '
            'ON messages(role, chat_id, created_at)',
          );
        }
        if (oldVersion < 18) {
          // Duplicate mcp_servers rows (same name, different ids) are cleaned
          // in [dedupeMcpServersByName] on first open after this migrate.
          await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_mcp_servers_name '
            'ON mcp_servers(name COLLATE NOCASE)',
          );
        }
        if (oldVersion < 19) {
          await _createSkillTables(db);
          await db.execute(
            'CREATE UNIQUE INDEX IF NOT EXISTS idx_skills_name_unique '
            'ON skills(name COLLATE NOCASE)',
          );
        }
        if (oldVersion < 20) {
          // Skills created in the <19 step already include these columns when
          // using the current CREATE TABLE — only ALTER for DBs that had v19
          // without bundle/targets.
          await _addColumnIfMissing(
            db,
            table: 'skills',
            column: 'bundle_json',
            sql:
                "ALTER TABLE skills ADD COLUMN bundle_json TEXT NOT NULL DEFAULT '[]'",
          );
          await _addColumnIfMissing(
            db,
            table: 'skill_host_links',
            column: 'targets_json',
            sql: 'ALTER TABLE skill_host_links ADD COLUMN targets_json TEXT',
          );
        }
        if (oldVersion < 21) {
          // The scan this used to run here (four `LIKE '%…%'` over every tool
          // row, inside the migration transaction) held a 40 MB chat's first
          // launch on a blank screen. It is a one-shot cleanup, not schema, so
          // it runs after open instead — see [_runDeferredMaintenance].
          _pendingInlineImageSweep = true;
        }
        if (oldVersion < 22) {
          await _createArchonTables(db);
        }
        if (oldVersion < 24) {
          // v23 shipped this as a single `delivered_user_id`, which only ever
          // remembered the last accepted prompt. A chat can have more than one
          // in flight, so it is a list now; the old column is left where it is
          // and read by nothing.
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'delivered_user_ids',
            sql: 'ALTER TABLE chats ADD COLUMN delivered_user_ids TEXT',
          );
        }
        if (oldVersion < 25) {
          await normalizeNaiveTimestamps(db);
        }
        if (oldVersion < 26) {
          await _addColumnIfMissing(
            db,
            table: 'chats',
            column: 'model_updated_at',
            sql: 'ALTER TABLE chats ADD COLUMN model_updated_at TEXT',
          );
          // Seed from the title clock, which was already a deliberate "a human
          // chose this" stamp, so a first sync after the update does not treat
          // every model as un-clocked and hand it to the chattiest device.
          await db.execute(
            'UPDATE chats SET model_updated_at = title_updated_at '
            'WHERE model_updated_at IS NULL AND model_id IS NOT NULL',
          );
        }
        if (oldVersion < 27) {
          await _createBrowserTables(db);
        }
      },
    );
  }

  /// True when the v21 inline-image cleanup still has to run after open.
  bool _pendingInlineImageSweep = false;
  bool _maintenanceRan = false;

  /// One-shot cleanups that must not sit inside the migration transaction.
  ///
  /// Fire-and-forget after the database is usable, so the first frame never
  /// waits on a full-table scan or on the filesystem.
  Future<void> _runDeferredMaintenance(Database db) async {
    if (_maintenanceRan) return;
    _maintenanceRan = true;
    if (_pendingInlineImageSweep) {
      _pendingInlineImageSweep = false;
      try {
        await stripInlineToolImages(db);
      } catch (e) {
        // Retry on the next launch rather than hold the app open.
        _pendingInlineImageSweep = true;
        SafeLog.d('inline image sweep failed', e);
      }
    }
    try {
      final rows = await db.query('chats', columns: ['id']);
      await ChatImageCodec.sweepOrphanImageDirs({
        for (final row in rows) row['id']! as String,
      });
    } catch (e) {
      SafeLog.d('orphan chat image sweep failed', e);
    }
  }

  /// Every timestamp column this app writes, by table.
  ///
  /// Kept here (not derived) so the v25 rewrite and its test name the same set.
  @visibleForTesting
  static const timestampColumns = <String, List<String>>{
    'hosts': ['created_at'],
    'repos': ['created_at'],
    'chats': [
      'created_at',
      'updated_at',
      'last_read_at',
      'title_updated_at',
      'model_updated_at',
    ],
    'messages': ['created_at'],
    'mcp_servers': ['created_at'],
    'skills': ['created_at'],
    'scheduled_jobs': [
      'created_at',
      'updated_at',
      'next_run_at',
      'last_run_at',
    ],
    'archon_managed': ['updated_at', 'done_at'],
    'browsers': ['created_at', 'updated_at', 'last_opened_at'],
    'browser_history': ['visited_at'],
  };

  /// Rewrite naive (`…T10:00:00.000`) timestamps as UTC (`…T09:00:00.000Z`).
  ///
  /// Everything in SQLite is TEXT and every ordering and watermark compare is a
  /// *string* compare. Rows written by `DateTime.now().toIso8601String()` were
  /// device-local with no suffix while the host always wrote `Z`, so for a CET
  /// user host-written rows sorted an hour behind local ones: the Agents list
  /// stopped sorting by activity, unread badges counted the wrong rows, and
  /// [touchChatActivity]'s forward-only guard silently refused writes.
  ///
  /// A naive stamp carries no zone, so the only reading available is "device
  /// local at the time it was written" — approximated here by the device's
  /// offset now. Rows that already carry `Z` or an explicit offset are left
  /// exactly as they are, which makes this re-runnable.
  @visibleForTesting
  static Future<void> normalizeNaiveTimestamps(
    DatabaseExecutor db, {
    Duration? offset,
  }) async {
    final minutes = (offset ?? DateTime.now().timeZoneOffset).inMinutes;
    // local = utc + offset, so utc = local - offset.
    final shift = '${-minutes} minutes';
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    final present = {for (final row in tables) '${row['name']}'};
    for (final entry in timestampColumns.entries) {
      if (!present.contains(entry.key)) continue;
      final info = await db.rawQuery('PRAGMA table_info(${entry.key})');
      final columns = {for (final row in info) '${row['name']}'};
      for (final column in entry.value) {
        if (!columns.contains(column)) continue;
        await db.rawUpdate(
          'UPDATE ${entry.key} '
          "SET $column = strftime('%Y-%m-%dT%H:%M:%fZ', $column, ?) "
          'WHERE $column IS NOT NULL '
          // Date-shaped only; a value SQLite cannot read yields NULL from
          // strftime and would otherwise erase the column.
          "AND $column LIKE '____-__-__T%' "
          "AND $column NOT LIKE '%Z' "
          // Chars 11+ are the time part, so a '+' or '-' there is an offset
          // (the date's own hyphens live in chars 1-10).
          "AND substr($column, 11) NOT LIKE '%+%' "
          "AND substr($column, 11) NOT LIKE '%-%' "
          "AND strftime('%Y-%m-%dT%H:%M:%fZ', $column, ?) IS NOT NULL",
          [shift, shift],
        );
      }
    }
  }

  /// Which agents Archon looks after, and what "done" means for each.
  ///
  /// Its own table rather than columns on `chats`: this is Archon's brief
  /// about an agent, not something the agent itself has, and it is deleted
  /// with the chat it refers to.
  static Future<void> _createArchonTables(DatabaseExecutor db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS archon_managed (
  chat_id TEXT PRIMARY KEY NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 0,
  goal TEXT,
  note TEXT,
  done_at TEXT,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (chat_id) REFERENCES chats (id) ON DELETE CASCADE
)
''');
  }

  /// The in-app browsers and the per-host pages they have been to.
  ///
  /// History hangs off the host, not the browser: the URL bar suggests what
  /// *that machine* has reached, and a second browser on the same host should
  /// start with the first one's history rather than a blank list.
  static Future<void> _createBrowserTables(DatabaseExecutor db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS browsers (
  id TEXT PRIMARY KEY NOT NULL,
  host_id TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  url TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  last_opened_at TEXT,
  FOREIGN KEY (host_id) REFERENCES hosts (id) ON DELETE CASCADE
)
''');
    await db.execute('''
CREATE TABLE IF NOT EXISTS browser_history (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  host_id TEXT NOT NULL,
  url TEXT NOT NULL,
  title TEXT NOT NULL DEFAULT '',
  visited_at TEXT NOT NULL,
  FOREIGN KEY (host_id) REFERENCES hosts (id) ON DELETE CASCADE
)
''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_browsers_host ON browsers(host_id)',
    );
    // Every history read is "this host, newest first" — suggestions under the
    // URL bar are typed into, so this has to stay cheap as the table grows.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_browser_history_host_time '
      'ON browser_history(host_id, visited_at DESC)',
    );
  }

  /// SQLite has no IF NOT EXISTS for ADD COLUMN — check first.
  static Future<void> _addColumnIfMissing(
    DatabaseExecutor db, {
    required String table,
    required String column,
    required String sql,
  }) async {
    final rows = await db.rawQuery('PRAGMA table_info($table)');
    final exists = rows.any((r) => '${r['name']}' == column);
    if (exists) return;
    await db.execute(sql);
  }

  bool _mcpDeduped = false;

  /// Collapse duplicate MCP definitions that share a name (case-insensitive).
  ///
  /// Remote sync used to mint a new UUID stub whenever it raced or when a
  /// configured row and a probe stub both existed — the settings list then
  /// showed the same server many times.
  Future<int> dedupeMcpServersByName() async {
    final db = await database;
    final rows = await db.query('mcp_servers', orderBy: 'name COLLATE NOCASE');
    final all = rows.map(McpServer.fromMap).toList();
    if (all.length < 2) return 0;

    final groups = <String, List<McpServer>>{};
    for (final mcp in all) {
      final key = mcp.name.trim().toLowerCase();
      if (key.isEmpty) continue;
      (groups[key] ??= <McpServer>[]).add(mcp);
    }

    var removed = 0;
    for (final group in groups.values) {
      if (group.length < 2) continue;
      group.sort(_mcpDedupeRank);
      final winner = group.first;
      for (final loser in group.skip(1)) {
        await _reassignMcpLinks(fromId: loser.id, toId: winner.id);
        await db.delete('mcp_servers', where: 'id = ?', whereArgs: [loser.id]);
        removed++;
      }
      // Normalize stored name to trimmed form.
      if (winner.name != winner.name.trim()) {
        await upsertMcpServer(
          McpServer(
            id: winner.id,
            name: winner.name.trim(),
            transport: winner.transport,
            command: winner.command,
            args: winner.args,
            url: winner.url,
            env: winner.env,
            createdAt: winner.createdAt,
          ),
        );
      }
    }
    return removed;
  }

  static int _mcpDedupeRank(McpServer a, McpServer b) {
    int score(McpServer m) {
      var s = 0;
      if ((m.url ?? '').trim().isNotEmpty) s += 4;
      if ((m.command ?? '').trim().isNotEmpty) s += 4;
      if (m.env.isNotEmpty) s += 2;
      if (m.args.isNotEmpty) s += 1;
      return s;
    }

    final byScore = score(b).compareTo(score(a));
    if (byScore != 0) return byScore;
    return a.createdAt.compareTo(b.createdAt);
  }

  Future<void> _reassignMcpLinks({
    required String fromId,
    required String toId,
  }) async {
    if (fromId == toId) return;
    final losers = await listMcpHostLinks(mcpId: fromId);
    for (final link in losers) {
      final existing = await listMcpHostLinks(mcpId: toId, hostId: link.hostId);
      if (existing.isEmpty) {
        await upsertMcpHostLink(
          McpHostLink(
            mcpId: toId,
            hostId: link.hostId,
            enabled: link.enabled,
            installStatus: link.installStatus,
            installDetail: link.installDetail,
            targets: link.targets,
          ),
        );
      } else {
        final keep = existing.first;
        final mergedTargets = <McpClientTarget>{
          ...keep.targets,
          ...link.targets,
        }.toList();
        final preferLoser =
            link.installStatus == McpHostInstallStatus.installed &&
            keep.installStatus != McpHostInstallStatus.installed;
        await upsertMcpHostLink(
          keep.copyWith(
            enabled: keep.enabled || link.enabled,
            installStatus: preferLoser
                ? link.installStatus
                : keep.installStatus,
            installDetail: preferLoser
                ? link.installDetail
                : (keep.installDetail ?? link.installDetail),
            targets: mergedTargets,
          ),
        );
      }
      await deleteMcpHostLink(fromId, link.hostId);
    }
  }

  Future<McpServer?> findMcpServerByName(String name) async {
    final key = name.trim().toLowerCase();
    if (key.isEmpty) return null;
    final db = await database;
    final rows = await db.query('mcp_servers', orderBy: 'name COLLATE NOCASE');
    for (final row in rows) {
      final mcp = McpServer.fromMap(row);
      if (mcp.name.trim().toLowerCase() == key) return _withEnvValues(mcp);
    }
    return null;
  }

  /// Ensure duplicates are collapsed once per process (and after v18 migrate).
  Future<void> ensureMcpServersDeduped() async {
    if (_mcpDeduped) return;
    // Mark early so nested listMcpServers/dedupe calls don't re-enter.
    _mcpDeduped = true;
    try {
      // Use the open DB without going through listMcpServers (avoids recursion).
      final db = await database;
      final rows = await db.query(
        'mcp_servers',
        orderBy: 'name COLLATE NOCASE',
      );
      final all = rows.map(McpServer.fromMap).toList();
      if (all.length >= 2) {
        final groups = <String, List<McpServer>>{};
        for (final mcp in all) {
          final key = mcp.name.trim().toLowerCase();
          if (key.isEmpty) continue;
          (groups[key] ??= <McpServer>[]).add(mcp);
        }
        for (final group in groups.values) {
          if (group.length < 2) continue;
          group.sort(_mcpDedupeRank);
          final winner = group.first;
          for (final loser in group.skip(1)) {
            await _reassignMcpLinks(fromId: loser.id, toId: winner.id);
            await db.delete(
              'mcp_servers',
              where: 'id = ?',
              whereArgs: [loser.id],
            );
          }
          if (winner.name != winner.name.trim()) {
            await _upsertInPlace(
              db,
              'mcp_servers',
              McpServer(
                id: winner.id,
                name: winner.name.trim(),
                transport: winner.transport,
                command: winner.command,
                args: winner.args,
                url: winner.url,
                env: winner.env,
                createdAt: winner.createdAt,
              ).toMap(),
            );
          }
        }
      }
      await db.execute(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_mcp_servers_name_unique '
        'ON mcp_servers(name COLLATE NOCASE)',
      );
    } catch (_) {
      _mcpDeduped = false;
      rethrow;
    }
  }

  static Future<void> _createScheduledJobsTable(Database db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS scheduled_jobs (
  id TEXT PRIMARY KEY NOT NULL,
  number INTEGER NOT NULL DEFAULT 0,
  title TEXT NOT NULL,
  chat_id TEXT NOT NULL,
  prompt TEXT NOT NULL,
  kind TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  interval_minutes INTEGER,
  hour INTEGER,
  minute INTEGER,
  weekdays TEXT,
  next_run_at TEXT NOT NULL,
  last_run_at TEXT,
  last_error TEXT,
  done_prompt TEXT,
  context_summary TEXT,
  repeat_until_done INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  FOREIGN KEY (chat_id) REFERENCES chats (id) ON DELETE CASCADE
)''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_scheduled_jobs_next '
      'ON scheduled_jobs(enabled, next_run_at)',
    );
  }

  static Future<void> _addScheduledJobHostFields(Database db) async {
    final info = await db.rawQuery('PRAGMA table_info(scheduled_jobs)');
    final names = {for (final c in info) c['name'] as String?};
    if (!names.contains('done_prompt')) {
      await db.execute(
        'ALTER TABLE scheduled_jobs ADD COLUMN done_prompt TEXT',
      );
    }
    if (!names.contains('context_summary')) {
      await db.execute(
        'ALTER TABLE scheduled_jobs ADD COLUMN context_summary TEXT',
      );
    }
    if (!names.contains('repeat_until_done')) {
      await db.execute(
        'ALTER TABLE scheduled_jobs ADD COLUMN repeat_until_done '
        'INTEGER NOT NULL DEFAULT 0',
      );
    }
  }

  /// Adds [number] if missing (v9 installs) and backfills 1…N by created_at.
  static Future<void> _ensureScheduledJobNumbers(Database db) async {
    final info = await db.rawQuery('PRAGMA table_info(scheduled_jobs)');
    final hasNumber = info.any((c) => c['name'] == 'number');
    if (!hasNumber) {
      await db.execute(
        'ALTER TABLE scheduled_jobs ADD COLUMN number INTEGER NOT NULL DEFAULT 0',
      );
    }
    final rows = await db.query('scheduled_jobs', orderBy: 'created_at ASC');
    for (var i = 0; i < rows.length; i++) {
      final current = rows[i]['number'] as int? ?? 0;
      if (current > 0) continue;
      await db.update(
        'scheduled_jobs',
        {'number': i + 1},
        where: 'id = ?',
        whereArgs: [rows[i]['id']],
      );
    }
  }

  static Future<void> _addSortOrderColumns(Database db) async {
    for (final table in const ['hosts', 'repos', 'chats']) {
      await _addColumnIfMissing(
        db,
        table: table,
        column: 'sort_order',
        sql:
            'ALTER TABLE $table ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0',
      );
    }

    final hosts = await db.query('hosts', orderBy: 'alias COLLATE NOCASE');
    for (var i = 0; i < hosts.length; i++) {
      await db.update(
        'hosts',
        {'sort_order': i},
        where: 'id = ?',
        whereArgs: [hosts[i]['id']],
      );
    }

    final hostIds = hosts.map((h) => h['id']! as String).toList();
    for (final hostId in hostIds) {
      final repos = await db.query(
        'repos',
        where: 'host_id = ?',
        whereArgs: [hostId],
        orderBy: 'name COLLATE NOCASE',
      );
      for (var i = 0; i < repos.length; i++) {
        await db.update(
          'repos',
          {'sort_order': i},
          where: 'id = ?',
          whereArgs: [repos[i]['id']],
        );
      }
    }

    final repos = await db.query('repos');
    for (final repo in repos) {
      final chats = await db.query(
        'chats',
        where: 'repo_id = ?',
        whereArgs: [repo['id']],
        orderBy: 'updated_at DESC',
      );
      for (var i = 0; i < chats.length; i++) {
        await db.update(
          'chats',
          {'sort_order': i},
          where: 'id = ?',
          whereArgs: [chats[i]['id']],
        );
      }
    }
  }

  static Future<void> _createMcpTables(Database db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS mcp_servers (
  id TEXT PRIMARY KEY NOT NULL,
  name TEXT NOT NULL,
  transport TEXT NOT NULL,
  command TEXT,
  args_json TEXT,
  url TEXT,
  env_json TEXT,
  created_at TEXT NOT NULL
)''');
    await db.execute('''
CREATE TABLE IF NOT EXISTS mcp_host_links (
  mcp_id TEXT NOT NULL,
  host_id TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  install_status TEXT NOT NULL DEFAULT 'pending',
  install_detail TEXT,
  targets_json TEXT,
  PRIMARY KEY (mcp_id, host_id),
  FOREIGN KEY (mcp_id) REFERENCES mcp_servers (id) ON DELETE CASCADE,
  FOREIGN KEY (host_id) REFERENCES hosts (id) ON DELETE CASCADE
)''');
  }

  static Future<void> _createSkillTables(Database db) async {
    await db.execute('''
CREATE TABLE IF NOT EXISTS skills (
  id TEXT PRIMARY KEY NOT NULL,
  name TEXT NOT NULL,
  description TEXT NOT NULL DEFAULT '',
  body_markdown TEXT NOT NULL DEFAULT '',
  disable_model_invocation INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  bundle_json TEXT NOT NULL DEFAULT '[]'
)''');
    await db.execute('''
CREATE TABLE IF NOT EXISTS skill_host_links (
  skill_id TEXT NOT NULL,
  host_id TEXT NOT NULL,
  enabled INTEGER NOT NULL DEFAULT 1,
  install_status TEXT NOT NULL DEFAULT 'pending',
  install_detail TEXT,
  targets_json TEXT,
  PRIMARY KEY (skill_id, host_id),
  FOREIGN KEY (skill_id) REFERENCES skills (id) ON DELETE CASCADE,
  FOREIGN KEY (host_id) REFERENCES hosts (id) ON DELETE CASCADE
)''');
  }

  Future<List<Host>> listHosts() async {
    final db = await database;
    final rows = await db.query(
      'hosts',
      orderBy: 'sort_order ASC, alias COLLATE NOCASE',
    );
    return [
      for (final row in rows)
        // A desktop's "This Mac/PC" row arrives on phones via .ag import;
        // 127.0.0.1 there is the phone itself.
        if (isDesktopLocalHostPlatform || row['id'] != kLocalThisComputerHostId)
          Host.fromMap(row),
    ];
  }

  Future<int> nextHostSortOrder() async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(MAX(sort_order), -1) + 1 AS n FROM hosts',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<void> reorderHosts(List<String> orderedIds) async {
    final db = await database;
    await db.transaction((txn) async {
      for (var i = 0; i < orderedIds.length; i++) {
        await txn.update(
          'hosts',
          {'sort_order': i},
          where: 'id = ?',
          whereArgs: [orderedIds[i]],
        );
      }
    });
  }

  Future<Host?> getHost(String id) async {
    final db = await database;
    final rows = await db.query('hosts', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return Host.fromMap(rows.first);
  }

  /// Insert [row], or update the row with the same [key] in place.
  ///
  /// Never `INSERT OR REPLACE` into a table something references. SQLite
  /// runs REPLACE as a delete followed by an insert, and with foreign keys on
  /// the delete cascades: upserting a chat on every status change silently
  /// emptied that chat's messages. That is why local history never outlived
  /// a reconnect, and why a second device opened an empty transcript even
  /// though the host had just handed it the whole thing.
  Future<void> _upsertInPlace(
    DatabaseExecutor db,
    String table,
    Map<String, Object?> row, {
    String key = 'id',
  }) async {
    final updated = await db.update(
      table,
      row,
      where: '$key = ?',
      whereArgs: [row[key]],
    );
    if (updated > 0) return;
    final inserted = await db.insert(
      table,
      row,
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    // Ignored means another writer got there first; the row exists now.
    if (inserted == 0) {
      await db.update(table, row, where: '$key = ?', whereArgs: [row[key]]);
    }
  }

  Future<void> upsertHost(Host host) async {
    final db = await database;
    await _upsertInPlace(db, 'hosts', host.toMap());
  }

  /// Run [action] as one SQLite transaction.
  ///
  /// Only for multi-table writes that must land together — `.ag` import wrote
  /// row by row and a single foreign-key failure left the user with half a
  /// config. Use the `…In` writers below inside it: the plain methods go
  /// through [database] and would deadlock against the open transaction.
  Future<T> withTransaction<T>(
    Future<T> Function(DatabaseExecutor txn) action,
  ) async {
    final db = await database;
    return db.transaction<T>(action);
  }

  Future<void> upsertHostIn(DatabaseExecutor txn, Host host) =>
      _upsertInPlace(txn, 'hosts', host.toMap());

  Future<void> upsertRepoIn(DatabaseExecutor txn, Repo repo) =>
      _upsertInPlace(txn, 'repos', repo.toMap());

  Future<void> upsertSkillIn(DatabaseExecutor txn, AgentSkill skill) =>
      _upsertInPlace(txn, 'skills', skill.toMap());

  Future<void> upsertMcpServerIn(
    DatabaseExecutor txn,
    McpServer server,
  ) async => _upsertInPlace(txn, 'mcp_servers', await _mcpRow(txn, server));

  Future<void> upsertMcpHostLinkIn(DatabaseExecutor txn, McpHostLink link) =>
      txn.insert(
        'mcp_host_links',
        link.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  Future<void> upsertSkillHostLinkIn(
    DatabaseExecutor txn,
    SkillHostLink link,
  ) => txn.insert(
    'skill_host_links',
    link.toMap(),
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  Future<void> deleteHost(String id) async {
    final db = await database;
    await db.delete('hosts', where: 'id = ?', whereArgs: [id]);
  }

  Future<List<Repo>> listRepos({String? hostId}) async {
    final db = await database;
    final rows = hostId == null
        ? await db.query(
            'repos',
            orderBy: 'sort_order ASC, name COLLATE NOCASE',
          )
        : await db.query(
            'repos',
            where: 'host_id = ?',
            whereArgs: [hostId],
            orderBy: 'sort_order ASC, name COLLATE NOCASE',
          );
    return rows.map(Repo.fromMap).toList();
  }

  Future<int> nextRepoSortOrder(String hostId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(MAX(sort_order), -1) + 1 AS n FROM repos WHERE host_id = ?',
      [hostId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<void> reorderRepos(String hostId, List<String> orderedIds) async {
    final db = await database;
    await db.transaction((txn) async {
      for (var i = 0; i < orderedIds.length; i++) {
        await txn.update(
          'repos',
          {'sort_order': i},
          where: 'id = ? AND host_id = ?',
          whereArgs: [orderedIds[i], hostId],
        );
      }
    });
  }

  Future<Repo?> getRepo(String id) async {
    final db = await database;
    final rows = await db.query('repos', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return Repo.fromMap(rows.first);
  }

  /// Match ignoring trailing slashes (except root `/`).
  Future<Repo?> findRepoByHostAndPath(String hostId, String remotePath) async {
    final normalized = _normalizePath(remotePath);
    final repos = await listRepos(hostId: hostId);
    for (final repo in repos) {
      if (_normalizePath(repo.remotePath) == normalized) return repo;
    }
    return null;
  }

  Future<Repo> findOrCreateRepoByPath({
    required String hostId,
    required String remotePath,
    required String name,
  }) async {
    final path = _normalizePath(remotePath);
    final existing = await findRepoByHostAndPath(hostId, path);
    if (existing != null) return existing;
    final base = remoteBasename(path);
    final repo = Repo(
      id: const Uuid().v4(),
      hostId: hostId,
      name: name.trim().isEmpty ? base : name.trim(),
      remotePath: path,
      sortOrder: await nextRepoSortOrder(hostId),
      createdAt: DateTime.now(),
    );
    await upsertRepo(repo);
    return repo;
  }

  static String _normalizePath(String path) => normalizeRemotePath(path);

  Future<void> upsertRepo(Repo repo) async {
    final db = await database;
    await _upsertInPlace(db, 'repos', repo.toMap());
  }

  Future<void> deleteRepo(String id) async {
    final db = await database;
    await db.delete('repos', where: 'id = ?', whereArgs: [id]);
  }

  /// Chats of one repo, newest activity first — the same order as
  /// [listAllChats].
  ///
  /// This used to lead with `sort_order`, which nothing ever reorders (it is
  /// assigned once by [nextChatSortOrder]), so the clause only ever meant
  /// "creation order" and made the two list methods disagree.
  Future<List<Chat>> listChats(String repoId) async {
    final db = await database;
    final rows = await db.query(
      'chats',
      where: 'repo_id = ?',
      whereArgs: [repoId],
      orderBy: 'updated_at DESC',
    );
    return rows.map(Chat.fromMap).toList();
  }

  Future<List<Chat>> listAllChats() async {
    final db = await database;
    final rows = await db.query('chats', orderBy: 'updated_at DESC');
    return rows.map(Chat.fromMap).toList();
  }

  Future<int> nextChatSortOrder(String repoId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(MAX(sort_order), -1) + 1 AS n FROM chats WHERE repo_id = ?',
      [repoId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<Chat?> getChat(String id) async {
    final db = await database;
    final rows = await db.query('chats', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return Chat.fromMap(rows.first);
  }

  Future<void> upsertChat(Chat chat) async {
    final db = await database;
    final row = chat.toMap();
    // A full-row replace would otherwise let any caller carrying an older Chat
    // snapshot rewind the read watermark, or wipe the outbound queue and the
    // delivery marker — neither of which [Chat] carries.
    final existing = await db.query(
      'chats',
      columns: [
        'last_read_at',
        'outbound_queue',
        'delivered_user_ids',
        'last_auto_number',
      ],
      where: 'id = ?',
      whereArgs: [chat.id],
    );
    if (existing.isNotEmpty) {
      final current = existing.first['last_read_at'] as String?;
      final incoming = row['last_read_at'] as String?;
      if (current != null &&
          (incoming == null || current.compareTo(incoming) > 0)) {
        row['last_read_at'] = current;
      }
      row['outbound_queue'] = existing.first['outbound_queue'];
      row['delivered_user_ids'] = existing.first['delivered_user_ids'];
      // Keep the automation badge unless this write explicitly sets one.
      if (row['last_auto_number'] == null) {
        row['last_auto_number'] = existing.first['last_auto_number'];
      }
    }
    await _upsertInPlace(db, 'chats', row);
  }

  /// Persist the in-memory outbound prompt queue for [chatId].
  Future<void> setOutboundQueue(String chatId, List<ChatMessage> queue) async {
    final db = await database;
    final payload = queue.isEmpty
        ? null
        : jsonEncode(queue.map((m) => m.toMap()).toList());
    await db.update(
      'chats',
      {'outbound_queue': payload},
      where: 'id = ?',
      whereArgs: [chatId],
    );
  }

  Future<List<ChatMessage>> getOutboundQueue(String chatId) async {
    final db = await database;
    final rows = await db.query(
      'chats',
      columns: ['outbound_queue'],
      where: 'id = ?',
      whereArgs: [chatId],
      limit: 1,
    );
    if (rows.isEmpty) return const [];
    final raw = rows.first['outbound_queue'] as String?;
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((m) => ChatMessage.fromMap(Map<String, Object?>.from(m)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  /// Ids of user messages this device has handed to the host for [chatId].
  ///
  /// The transcript alone cannot tell a send that never left the phone from a
  /// turn the user stopped — both end on a user bubble with no reply. Without
  /// this record the recovery in [ChatSessionRuntime] re-sent the second kind
  /// on every reconnect, which looks like an old message being sent again out
  /// of nowhere.
  ///
  /// Durable on purpose: an in-memory record is empty on every launch, which is
  /// exactly when the recovery runs. Newest last; the caller bounds the list.
  Future<void> setDeliveredUserIds(String chatId, List<String> ids) async {
    final db = await database;
    await db.update(
      'chats',
      {'delivered_user_ids': ids.isEmpty ? null : jsonEncode(ids)},
      where: 'id = ?',
      whereArgs: [chatId],
    );
  }

  /// Add one id to [setDeliveredUserIds]'s list, for a delivery made outside a
  /// [ChatSessionRuntime] — an Archon relay has no in-memory list to mirror.
  Future<void> appendDeliveredUserId(String chatId, String id) async {
    if (id.isEmpty) return;
    final ids = List<String>.from(await getDeliveredUserIds(chatId));
    if (ids.contains(id)) return;
    ids.add(id);
    if (ids.length > 200) ids.removeRange(0, ids.length - 200);
    await setDeliveredUserIds(chatId, ids);
  }

  Future<List<String>> getDeliveredUserIds(String chatId) async {
    final db = await database;
    final rows = await db.query(
      'chats',
      columns: ['delivered_user_ids'],
      where: 'id = ?',
      whereArgs: [chatId],
      limit: 1,
    );
    if (rows.isEmpty) return const [];
    final raw = rows.first['delivered_user_ids'] as String?;
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded.whereType<String>().toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> deleteChat(String id) async {
    final db = await database;
    await db.delete('chats', where: 'id = ?', whereArgs: [id]);
    // The row cascades to messages; the picked images it referenced live on
    // disk and used to stay there for the life of the install.
    await ChatImageCodec.deleteChatImages(id);
  }

  Future<List<ChatMessage>> listMessages(String chatId) async {
    final db = await database;
    final rows = await db.query(
      'messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'created_at ASC, rowid ASC',
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// Newest [limit] messages (ASC order) — for fast chat open without loading
  /// the full history into memory on the UI isolate.
  Future<List<ChatMessage>> listRecentMessages(
    String chatId, {
    int limit = 250,
  }) async {
    final db = await database;
    final rows = await db.query(
      'messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      // Reverse below restores chronological + insertion order, including
      // deterministic ordering when two events share the same timestamp.
      orderBy: 'created_at DESC, rowid DESC',
      limit: limit,
    );
    return rows.reversed.map(ChatMessage.fromMap).toList();
  }

  /// Chronological messages for a chat (full local archive). Prefer
  /// [listRecentMessagesByBytes] for UI opens.
  /// One-off: drop base64 image blobs from stored tool rows (see
  /// [stripInlineImages]). A handful of image `Read`s made chats tens of MB.
  @visibleForTesting
  static Future<void> stripInlineToolImages(DatabaseExecutor db) async {
    final rows = await db.rawQuery(
      "SELECT id, content FROM messages WHERE role = 'tool' "
      'AND length(content) > 2048 AND ('
      "content LIKE '%iVBORw0KGgo%' OR content LIKE '%/9j/%' OR "
      "content LIKE '%R0lGOD%' OR content LIKE '%UklGR%')",
    );
    for (final row in rows) {
      final content = row['content']! as String;
      final stripped = stripInlineImages(content);
      if (stripped.length == content.length) continue;
      await db.update(
        'messages',
        {'content': stripped},
        where: 'id = ?',
        whereArgs: [row['id']],
      );
    }
  }

  Future<List<ChatMessage>> listMessagesChronological(String chatId) async {
    final db = await database;
    final rows = await db.query(
      'messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'created_at ASC, rowid ASC',
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// How many of the newest [available] rows fit in [maxBytes].
  ///
  /// Reads byte lengths only. Deserializing whole rows to decide what to keep
  /// meant opening a chat cost the entire archive — a 12 MB transcript was
  /// 12 MB of row decoding on the UI isolate to display the newest 1 MiB, all
  /// of it behind the opening spinner. Cost now tracks the window, not history.
  Future<int> _windowRowCount(
    DatabaseExecutor db,
    String chatId, {
    required int maxBytes,
    int? limitToOldest,
  }) async {
    if (maxBytes <= 0) return 0;
    // CAST to BLOB so this is UTF-8 bytes, matching [chatMessageBytes];
    // LENGTH on TEXT counts characters and would over-admit non-ASCII chats.
    final sizes = await db.rawQuery(
      'SELECT LENGTH(CAST(content AS BLOB)) AS n FROM messages '
      'WHERE chat_id = ? ORDER BY created_at DESC, rowid DESC'
      '${limitToOldest != null ? ' LIMIT -1 OFFSET ?' : ''}',
      [chatId, ?limitToOldest],
    );
    var kept = 0;
    var used = 0;
    for (final row in sizes) {
      final bytes = ((row['n'] as int?) ?? 0) + kTranscriptRowOverheadBytes;
      if (kept > 0 && used + bytes > maxBytes) break;
      kept++;
      used += bytes;
    }
    return kept;
  }

  /// Rows of [chatId] at [offset], chronological — the window only.
  Future<List<ChatMessage>> _windowRows(
    DatabaseExecutor db,
    String chatId, {
    required int offset,
    required int limit,
  }) async {
    if (limit <= 0) return const [];
    final rows = await db.query(
      'messages',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      orderBy: 'created_at ASC, rowid ASC',
      limit: limit,
      offset: offset,
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// Chronological index of [messageId], or -1 when this store has never
  /// seen it (a live segment, or a row only the host holds).
  Future<int> _chronologicalIndexOf(
    DatabaseExecutor db,
    String chatId,
    String messageId,
  ) async {
    final self = await db.query(
      'messages',
      columns: ['created_at', 'rowid'],
      where: 'chat_id = ? AND id = ?',
      whereArgs: [chatId, messageId],
      limit: 1,
    );
    if (self.isEmpty) return -1;
    final createdAt = self.first['created_at'];
    final rowid = self.first['rowid'];
    final before = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages WHERE chat_id = ? AND '
      '(created_at < ? OR (created_at = ? AND rowid < ?))',
      [chatId, createdAt, createdAt, rowid],
    );
    return (before.first['n'] as int?) ?? 0;
  }

  /// Last ~[maxBytes] of local message content (UTF-8), chronological.
  Future<({List<ChatMessage> messages, bool hasMore})>
  listRecentMessagesByBytes(String chatId, {required int maxBytes}) async {
    final db = await database;
    final total = await countMessages(chatId);
    if (total == 0) return (messages: const <ChatMessage>[], hasMore: false);
    final keep = await _windowRowCount(db, chatId, maxBytes: maxBytes);
    final messages = await _windowRows(
      db,
      chatId,
      offset: total - keep,
      limit: keep,
    );
    return (messages: messages, hasMore: keep < total);
  }

  /// Next older ~[maxBytes] before [beforeId], chronological.
  Future<({List<ChatMessage> messages, bool hasMore})> listOlderMessagesByBytes(
    String chatId, {
    required String beforeId,
    required int maxBytes,
  }) async {
    final db = await database;
    final total = await countMessages(chatId);
    if (total == 0) return (messages: const <ChatMessage>[], hasMore: false);
    final pivot = await _chronologicalIndexOf(db, chatId, beforeId);
    if (pivot == 0) {
      return (messages: const <ChatMessage>[], hasMore: false);
    }
    // An unknown pivot means everything stored is older than the view.
    final olderCount = pivot < 0 ? total : pivot;
    final keep = await _windowRowCount(
      db,
      chatId,
      maxBytes: maxBytes,
      limitToOldest: total - olderCount,
    );
    final messages = await _windowRows(
      db,
      chatId,
      offset: olderCount - keep,
      limit: keep,
    );
    return (messages: messages, hasMore: keep > 0 && keep < olderCount);
  }

  /// Archon's brief for [chatId], or null when it was never set.
  Future<ArchonBrief?> archonBrief(String chatId) async {
    final db = await database;
    final rows = await db.query(
      'archon_managed',
      where: 'chat_id = ?',
      whereArgs: [chatId],
      limit: 1,
    );
    return rows.isEmpty ? null : ArchonBrief.fromMap(rows.first);
  }

  Future<Map<String, ArchonBrief>> archonBriefs() async {
    final db = await database;
    final rows = await db.query('archon_managed');
    return {
      for (final row in rows)
        row['chat_id']! as String: ArchonBrief.fromMap(row),
    };
  }

  Future<void> saveArchonBrief(ArchonBrief brief) async {
    final db = await database;
    await db.insert(
      'archon_managed',
      brief.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteArchonBrief(String chatId) async {
    final db = await database;
    await db.delete(
      'archon_managed',
      where: 'chat_id = ?',
      whereArgs: [chatId],
    );
  }

  Future<int> countMessages(String chatId) async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages WHERE chat_id = ?',
      [chatId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<void> clearMessages(String chatId) async {
    final db = await database;
    await db.delete('messages', where: 'chat_id = ?', whereArgs: [chatId]);
  }

  Future<void> insertMessage(ChatMessage message) async {
    final db = await database;
    await db.insert('messages', message.toMap());
    if (message.role == MessageRole.user ||
        message.role == MessageRole.assistant) {
      await touchChatActivity(message.chatId, at: message.createdAt);
    }
  }

  Future<void> deleteMessage(String id) async {
    final db = await database;
    await db.delete('messages', where: 'id = ?', whereArgs: [id]);
  }

  Future<ChatMessage?> getMessage(String id) async {
    final db = await database;
    final rows = await db.query('messages', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return ChatMessage.fromMap(rows.first);
  }

  Future<List<ChatMessage>> getMessagesByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final db = await database;
    final unique = ids.toSet().toList();
    final placeholders = List.filled(unique.length, '?').join(',');
    final rows = await db.query(
      'messages',
      where: 'id IN ($placeholders)',
      whereArgs: unique,
    );
    final byId = {
      for (final row in rows) row['id']! as String: ChatMessage.fromMap(row),
    };
    return [
      for (final id in ids)
        if (byId[id] != null) byId[id]!,
    ];
  }

  /// Rewrite an existing row's content in place.
  ///
  /// Keeps the row's original `created_at`: tool updates used to stamp
  /// `now()`, which moved finished tools to the end of the chat on disk and
  /// knocked every host push off the cheap append path onto a full
  /// pull-merge-rewrite of the whole transcript.
  Future<void> updateMessage(ChatMessage message) async {
    final db = await database;
    await db.update(
      'messages',
      message.toMap()..remove('created_at'),
      where: 'id = ?',
      whereArgs: [message.id],
    );
  }

  /// Insert or overwrite a single message by id.
  ///
  /// Used to keep the row for an in-progress agent turn up to date as text
  /// streams in, so the transcript on disk never lags far behind the screen.
  Future<void> upsertMessage(ChatMessage message) async {
    final db = await database;
    final existing = await db.query(
      'messages',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [message.id],
      limit: 1,
    );
    await db.insert(
      'messages',
      message.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // Only bump list order on the first write of a user/assistant bubble —
    // streaming checkpoints must not reshuffle the Agents list every token.
    if (existing.isEmpty &&
        (message.role == MessageRole.user ||
            message.role == MessageRole.assistant)) {
      await touchChatActivity(message.chatId, at: message.createdAt);
    }
  }

  /// Move [chatId] to the top of the Agents list (newest activity first).
  ///
  /// Returns true when [updated_at] actually moved forward.
  Future<bool> touchChatActivity(String chatId, {DateTime? at}) async {
    final db = await database;
    final ts = isoUtc(at ?? DateTime.now());
    final n = await db.rawUpdate(
      'UPDATE chats SET updated_at = ? '
      'WHERE id = ? AND (updated_at IS NULL OR updated_at < ?)',
      [ts, chatId, ts],
    );
    return n > 0;
  }

  /// Replace all messages for a chat (destructive; only for an explicit reset).
  Future<void> replaceMessages(
    String chatId,
    List<ChatMessage> messages,
  ) async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.delete('messages', where: 'chat_id = ?', whereArgs: [chatId]);
      for (final m in messages) {
        await txn.insert(
          'messages',
          m.toMap(),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  /// Which of [ids] this chat already stores. Id column only — no bodies are
  /// read, so a reconnect can diff a thousand keys without decoding anything.
  Future<Set<String>> existingMessageIds(
    String chatId,
    List<String> ids,
  ) async {
    if (ids.isEmpty) return const <String>{};
    final db = await database;
    final found = <String>{};
    const idChunk = 300;
    for (var i = 0; i < ids.length; i += idChunk) {
      final chunk = ids.sublist(i, min(i + idChunk, ids.length));
      final rows = await db.query(
        'messages',
        columns: ['id'],
        where:
            'chat_id = ? AND id IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: [chatId, ...chunk],
      );
      for (final row in rows) {
        found.add(row['id']! as String);
      }
    }
    return found;
  }

  /// Union [incoming] into a chat's transcript, keyed by message id.
  ///
  /// New ids are inserted. For ids we already have, the longer body wins —
  /// that covers assistant checkpoints growing on another device while this
  /// one still holds the truncated copy. Identical role+content with a
  /// different id (phone vs ADSM) is skipped to avoid duplicate bubbles.
  Future<int> mergeMessages(String chatId, List<ChatMessage> incoming) async {
    if (incoming.isEmpty) return 0;
    final db = await database;
    var changed = 0;
    await db.transaction((txn) async {
      // Never deserialize the local transcript to merge a bounded host tail.
      // Tool rows carry 100 KB+ of JSON, so even a "recent window" of full
      // bodies is megabytes decoded on the UI isolate per connect. Compare by
      // a SQL-side fingerprint (role, length, head, tail) and fetch a full
      // body only when a fingerprint actually collides.
      final lengthById = <String, int>{};
      final ids = incoming.map((m) => m.id).toSet().toList(growable: false);
      const idChunk = 300;
      for (var i = 0; i < ids.length; i += idChunk) {
        final end = min(i + idChunk, ids.length);
        final chunk = ids.sublist(i, end);
        final rows = await txn.query(
          'messages',
          columns: ['id', 'length(content) AS len'],
          where:
              'chat_id = ? AND id IN (${List.filled(chunk.length, '?').join(',')})',
          whereArgs: [chatId, ...chunk],
        );
        for (final row in rows) {
          lengthById[row['id']! as String] = row['len']! as int;
        }
      }
      final duplicateWindow = max(1800, incoming.length * 2);
      final recent = await txn.query(
        'messages',
        columns: [
          'id',
          'role',
          'length(content) AS len',
          'substr(content, 1, $_fingerprintEdge) AS head',
          'substr(content, -$_fingerprintEdge) AS tail',
        ],
        where: 'chat_id = ?',
        whereArgs: [chatId],
        orderBy: 'created_at DESC, rowid DESC',
        limit: duplicateWindow,
      );
      // Fingerprint → local ids that share it (same-content candidates).
      //
      // Agent-side rows only, matching `host/adsm/transcript.py`. A user turn
      // carries a stable id minted once, and "yes" / "go on" genuinely recur:
      // folding those by body collapsed two real sends into one bubble on the
      // device while the host kept both, so the two sides disagreed about the
      // conversation.
      final candidates = <String, List<String>>{};
      for (final row in recent) {
        if (row['role'] == 'user') continue;
        candidates
            .putIfAbsent(
              _contentFingerprint(
                row['role']! as String,
                row['len']! as int,
                row['head']! as String,
                row['tail']! as String,
              ),
              () => [],
            )
            .add(row['id']! as String);
      }

      Future<bool> sameBodyExists(ChatMessage m, List<String> ids) async {
        for (final id in ids) {
          if (id == m.id) continue;
          final rows = await txn.query(
            'messages',
            columns: ['content'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (rows.isNotEmpty && rows.first['content'] == m.content) {
            return true;
          }
        }
        return false;
      }

      for (final m in incoming) {
        final runes = m.content.runes.toList(growable: false);
        final fp = _contentFingerprint(
          m.role.name,
          runes.length,
          _head(runes),
          _tail(runes),
        );
        final prevLen = lengthById[m.id];
        final byBody = m.role != MessageRole.user;
        if (prevLen == null) {
          if (byBody) {
            final twins = candidates[fp];
            if (twins != null && await sameBodyExists(m, twins)) {
              // Same bubble already present under another id.
              continue;
            }
          }
          await txn.insert(
            'messages',
            m.toMap(),
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
          lengthById[m.id] = runes.length;
          if (byBody) candidates.putIfAbsent(fp, () => []).add(m.id);
          changed++;
          continue;
        }
        if (runes.length > prevLen) {
          await txn.update(
            'messages',
            m.toMap(),
            where: 'id = ?',
            whereArgs: [m.id],
          );
          lengthById[m.id] = runes.length;
          if (byBody) candidates.putIfAbsent(fp, () => []).add(m.id);
          changed++;
        }
      }
    });
    return changed;
  }

  /// Characters of a message body compared at each end before a full read.
  static const int _fingerprintEdge = 160;

  // SQLite's length()/substr() count Unicode code points, not UTF-16 units,
  // so the Dart side works in runes to produce identical fingerprints.
  static String _head(List<int> runes) => String.fromCharCodes(
    runes.length <= _fingerprintEdge
        ? runes
        : runes.sublist(0, _fingerprintEdge),
  );

  static String _tail(List<int> runes) => String.fromCharCodes(
    runes.length <= _fingerprintEdge
        ? runes
        : runes.sublist(runes.length - _fingerprintEdge),
  );

  static String _contentFingerprint(
    String role,
    int length,
    String head,
    String tail,
  ) => '$role\u0000$length\u0000$head\u0000$tail';

  /// Mark everything in [chatId] up to [at] (default now) as seen.
  ///
  /// The watermark only ever moves forward. Long-lived runtimes hold a [Chat]
  /// snapshot from when the screen opened, and a stale write must not make
  /// already-read replies unread again — nor may a lagging device undo a read
  /// that another device already synced.
  Future<void> markChatRead(String chatId, {DateTime? at}) async {
    // UTC, like every other stored stamp: a naive local one compares as text
    // against host-written `Z` rows and marked the wrong replies read.
    final stamp = isoUtc(at ?? DateTime.now());
    final db = await database;
    await db.rawUpdate(
      'UPDATE chats SET last_read_at = ? '
      'WHERE id = ? AND (last_read_at IS NULL OR last_read_at < ?)',
      [stamp, chatId, stamp],
    );
  }

  /// How far back the unread badge looks. A reply older than this is not
  /// something the user is still waiting to be called back to.
  static const unreadWindow = Duration(days: 30);

  /// Unseen agent replies per chat, for the unread badge.
  ///
  /// Only assistant messages count: the user's own messages and tool noise are
  /// not something they need to be called back to.
  ///
  /// Bounded to [unreadWindow]: this runs on an ~8 s poll, and unbounded it
  /// counted every assistant row ever stored on every tick — on a chat with a
  /// null `last_read_at` that is the entire archive, each time.
  Future<Map<String, int>> unreadCounts() async {
    final db = await database;
    final since = isoUtc(DateTime.now().subtract(unreadWindow));
    final rows = await db.rawQuery('''
SELECT m.chat_id AS chat_id, COUNT(*) AS unread
FROM messages m
JOIN chats c ON c.id = m.chat_id
WHERE m.role = 'assistant'
  AND m.created_at > ?
  AND (c.last_read_at IS NULL OR m.created_at > c.last_read_at)
GROUP BY m.chat_id
''', [since]);
    return {
      for (final row in rows)
        row['chat_id'] as String: (row['unread'] as int?) ?? 0,
    };
  }

  /// Record what the host last said about [chatId], and when it said it.
  ///
  /// The agents list used to derive "working" from an in-memory runtime alone,
  /// so a chat nobody had opened on this device read idle while its agent was
  /// running — the one view a many-agents product cannot have wrong. The host
  /// already says so on the digest link's `tick`; this is where it lands.
  ///
  /// [asOf] is folded into the existing `status` column as `running@<iso>`
  /// rather than given a column of its own: a schema migration for a value
  /// that is worthless the moment it is stale is a poor trade, and the chats
  /// table has had fifteen bare `ALTER TABLE`s already. [Chat.fromMap] splits
  /// it back off, and anything that does not know about the suffix reads the
  /// status it always did.
  ///
  /// Writes only the status column: `updated_at` is the activity clock the
  /// agents list sorts by and `mergeSessionState` arbitrates on, and a status
  /// beat every ten seconds must not touch it.
  Future<void> updateChatStatus(
    String chatId,
    ChatStatus status, {
    DateTime? asOf,
  }) async {
    final db = await database;
    await db.update(
      'chats',
      {'status': encodeChatStatus(status, asOf)},
      where: 'id = ?',
      whereArgs: [chatId],
    );
  }

  Future<void> setJournalOffset(String chatId, int offset) async {
    final db = await database;
    await db.update(
      'chats',
      {'journal_offset': offset},
      where: 'id = ?',
      whereArgs: [chatId],
    );
  }

  // --- MCP ---

  Future<List<McpServer>> listMcpServers() async {
    try {
      await ensureMcpServersDeduped();
    } catch (_) {}
    final db = await database;
    final rows = await db.query('mcp_servers', orderBy: 'name COLLATE NOCASE');
    return [
      for (final row in rows) await _withEnvValues(McpServer.fromMap(row)),
    ];
  }

  Future<McpServer?> getMcpServer(String id) async {
    final db = await database;
    final rows = await db.query(
      'mcp_servers',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) return null;
    return _withEnvValues(McpServer.fromMap(rows.first));
  }

  Future<void> upsertMcpServer(McpServer server) async {
    final db = await database;
    await _upsertInPlace(db, 'mcp_servers', await _mcpRow(db, server));
  }

  Future<void> deleteMcpServer(String id) async {
    final db = await database;
    for (final key in await _storedEnvKeys(db, id)) {
      try {
        await _secrets.deleteMcpEnvValue(id, key);
      } catch (e) {
        SafeLog.d('mcp env secret delete failed', e);
      }
    }
    await db.delete('mcp_servers', where: 'id = ?', whereArgs: [id]);
  }

  // --- MCP env values: keys in SQLite, values in [SecureStore] ---
  //
  // `mcp_servers.env_json` sits unencrypted in `~/Documents` and most MCP env
  // entries are API tokens. The column keeps the *keys* (with `''` values) so
  // every shape that reads it still works; the values move to [SecureStore]
  // under `mcp_env_<id>_<key>`. [McpServer.env] is unchanged for callers — it
  // is still the full map — because this store rejoins the two on read.

  /// Env keys currently recorded for [mcpId].
  Future<Set<String>> _storedEnvKeys(DatabaseExecutor db, String mcpId) async {
    final rows = await db.query(
      'mcp_servers',
      columns: ['env_json'],
      where: 'id = ?',
      whereArgs: [mcpId],
      limit: 1,
    );
    if (rows.isEmpty) return const {};
    final raw = rows.first['env_json'] as String?;
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return {for (final k in decoded.keys) '$k'};
    } catch (_) {}
    return const {};
  }

  /// Row for [server] with its env values moved into [SecureStore].
  Future<Map<String, Object?>> _mcpRow(
    DatabaseExecutor db,
    McpServer server,
  ) async {
    final row = Map<String, Object?>.from(server.toMap());
    final keys = <String, String>{};
    for (final entry in server.env.entries) {
      // An empty value never overwrites the stored secret: a `.ag` import and
      // the host MCP probe both hand us key-only maps, and blanking here is
      // exactly how re-importing your own backup used to wipe every token.
      if (entry.value.isNotEmpty) {
        try {
          await _secrets.saveMcpEnvValue(server.id, entry.key, entry.value);
        } catch (e) {
          // No keystore (headless test, locked keychain): keep the value in
          // the column rather than lose what the user just typed.
          SafeLog.d('mcp env secret write failed', e);
          keys[entry.key] = entry.value;
          continue;
        }
      }
      keys[entry.key] = '';
    }
    // Drop secrets for keys this write removed.
    for (final gone in (await _storedEnvKeys(db, server.id))
        .where((k) => !keys.containsKey(k))) {
      try {
        await _secrets.deleteMcpEnvValue(server.id, gone);
      } catch (e) {
        SafeLog.d('mcp env secret delete failed', e);
      }
    }
    row['env_json'] = jsonEncode(keys);
    return row;
  }

  /// Put the [SecureStore] values back onto a row read from SQLite.
  Future<McpServer> _withEnvValues(McpServer server) async {
    if (server.env.isEmpty) return server;
    var legacy = false;
    final env = <String, String>{};
    for (final entry in server.env.entries) {
      if (entry.value.isNotEmpty) {
        // Written before the values moved out; migrated below.
        legacy = true;
        env[entry.key] = entry.value;
        continue;
      }
      try {
        env[entry.key] =
            await _secrets.readMcpEnvValue(server.id, entry.key) ?? '';
      } catch (e) {
        SafeLog.d('mcp env secret read failed', e);
        env[entry.key] = '';
      }
    }
    final merged = McpServer(
      id: server.id,
      name: server.name,
      transport: server.transport,
      command: server.command,
      args: server.args,
      url: server.url,
      env: env,
      createdAt: server.createdAt,
    );
    if (legacy) unawaited(_migrateMcpEnvValues(merged));
    return merged;
  }

  final Set<String> _envMigrating = {};

  /// Move one legacy row's plaintext env values into [SecureStore].
  Future<void> _migrateMcpEnvValues(McpServer server) async {
    if (!_envMigrating.add(server.id)) return;
    try {
      await upsertMcpServer(server);
    } catch (e) {
      SafeLog.d('mcp env secret migration failed', e);
    } finally {
      _envMigrating.remove(server.id);
    }
  }

  Future<List<McpHostLink>> listMcpHostLinks({
    String? mcpId,
    String? hostId,
  }) async {
    final db = await database;
    if (mcpId != null && hostId != null) {
      final rows = await db.query(
        'mcp_host_links',
        where: 'mcp_id = ? AND host_id = ?',
        whereArgs: [mcpId, hostId],
      );
      return rows.map(McpHostLink.fromMap).toList();
    }
    if (mcpId != null) {
      final rows = await db.query(
        'mcp_host_links',
        where: 'mcp_id = ?',
        whereArgs: [mcpId],
      );
      return rows.map(McpHostLink.fromMap).toList();
    }
    if (hostId != null) {
      final rows = await db.query(
        'mcp_host_links',
        where: 'host_id = ?',
        whereArgs: [hostId],
      );
      return rows.map(McpHostLink.fromMap).toList();
    }
    final rows = await db.query('mcp_host_links');
    return rows.map(McpHostLink.fromMap).toList();
  }

  Future<void> upsertMcpHostLink(McpHostLink link) async {
    final db = await database;
    await db.insert(
      'mcp_host_links',
      link.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteMcpHostLink(String mcpId, String hostId) async {
    final db = await database;
    await db.delete(
      'mcp_host_links',
      where: 'mcp_id = ? AND host_id = ?',
      whereArgs: [mcpId, hostId],
    );
  }

  /// MCP servers enabled for [hostId] (for ACP session/new).
  Future<List<McpServer>> listEnabledMcpsForHost(String hostId) async {
    final links = await listMcpHostLinks(hostId: hostId);
    final enabledIds = links
        .where((l) => l.enabled)
        .map((l) => l.mcpId)
        .toSet();
    if (enabledIds.isEmpty) return const [];
    final all = await listMcpServers();
    return all.where((m) => enabledIds.contains(m.id)).toList();
  }

  // --- Skills ---

  Future<List<AgentSkill>> listSkills() async {
    final db = await database;
    final rows = await db.query('skills', orderBy: 'name COLLATE NOCASE');
    return rows.map(AgentSkill.fromMap).toList();
  }

  Future<AgentSkill?> getSkill(String id) async {
    final db = await database;
    final rows = await db.query('skills', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return AgentSkill.fromMap(rows.first);
  }

  Future<AgentSkill?> findSkillByName(String name) async {
    final key = name.trim().toLowerCase();
    if (key.isEmpty) return null;
    final db = await database;
    final rows = await db.query('skills', orderBy: 'name COLLATE NOCASE');
    for (final row in rows) {
      final skill = AgentSkill.fromMap(row);
      if (skill.name.trim().toLowerCase() == key) return skill;
    }
    return null;
  }

  Future<void> upsertSkill(AgentSkill skill) async {
    final db = await database;
    await _upsertInPlace(db, 'skills', skill.toMap());
  }

  Future<void> deleteSkill(String id) async {
    final db = await database;
    await db.delete('skills', where: 'id = ?', whereArgs: [id]);
  }

  Future<List<SkillHostLink>> listSkillHostLinks({
    String? skillId,
    String? hostId,
  }) async {
    final db = await database;
    if (skillId != null && hostId != null) {
      final rows = await db.query(
        'skill_host_links',
        where: 'skill_id = ? AND host_id = ?',
        whereArgs: [skillId, hostId],
      );
      return rows.map(SkillHostLink.fromMap).toList();
    }
    if (skillId != null) {
      final rows = await db.query(
        'skill_host_links',
        where: 'skill_id = ?',
        whereArgs: [skillId],
      );
      return rows.map(SkillHostLink.fromMap).toList();
    }
    if (hostId != null) {
      final rows = await db.query(
        'skill_host_links',
        where: 'host_id = ?',
        whereArgs: [hostId],
      );
      return rows.map(SkillHostLink.fromMap).toList();
    }
    final rows = await db.query('skill_host_links');
    return rows.map(SkillHostLink.fromMap).toList();
  }

  Future<void> upsertSkillHostLink(SkillHostLink link) async {
    final db = await database;
    await db.insert(
      'skill_host_links',
      link.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteSkillHostLink(String skillId, String hostId) async {
    final db = await database;
    await db.delete(
      'skill_host_links',
      where: 'skill_id = ? AND host_id = ?',
      whereArgs: [skillId, hostId],
    );
  }

  Future<List<ScheduledJob>> listScheduledJobs() async {
    final db = await database;
    final rows = await db.query(
      'scheduled_jobs',
      orderBy: 'number ASC, created_at ASC',
    );
    return rows.map(ScheduledJob.fromMap).toList();
  }

  Future<ScheduledJob?> getScheduledJob(String id) async {
    final db = await database;
    final rows = await db.query(
      'scheduled_jobs',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) return null;
    return ScheduledJob.fromMap(rows.first);
  }

  Future<int> nextScheduledJobNumber() async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT COALESCE(MAX(number), 0) + 1 AS n FROM scheduled_jobs',
    );
    return (rows.first['n'] as int?) ?? 1;
  }

  Future<void> upsertScheduledJob(ScheduledJob job) async {
    final db = await database;
    await db.insert(
      'scheduled_jobs',
      job.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteScheduledJob(String id) async {
    final db = await database;
    await db.delete('scheduled_jobs', where: 'id = ?', whereArgs: [id]);
  }

  /// Every browser, most recently opened first (never-opened ones last).
  Future<List<Browser>> listBrowsers({String? hostId}) async {
    final db = await database;
    final rows = await db.query(
      'browsers',
      where: hostId == null ? null : 'host_id = ?',
      whereArgs: hostId == null ? null : [hostId],
      orderBy: 'last_opened_at IS NULL, last_opened_at DESC, created_at DESC',
    );
    return rows.map(Browser.fromMap).toList();
  }

  Future<Browser?> getBrowser(String id) async {
    final db = await database;
    final rows = await db.query('browsers', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return Browser.fromMap(rows.first);
  }

  Future<Browser> createBrowser({
    required String hostId,
    String title = 'New browser',
    String url = '',
  }) async {
    final now = DateTime.now();
    final browser = Browser(
      id: const Uuid().v4(),
      hostId: hostId,
      title: title,
      url: url,
      createdAt: now,
      updatedAt: now,
    );
    await upsertBrowser(browser);
    return browser;
  }

  Future<void> upsertBrowser(Browser browser) async {
    final db = await database;
    await _upsertInPlace(db, 'browsers', browser.toMap());
  }

  Future<void> deleteBrowser(String id) async {
    final db = await database;
    await db.delete('browsers', where: 'id = ?', whereArgs: [id]);
  }

  /// Stamp a browser as opened now, without touching its page.
  Future<void> touchBrowserOpened(String id) async {
    final db = await database;
    await db.update(
      'browsers',
      {'last_opened_at': isoUtc(DateTime.now())},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Remember where a browser got to.
  Future<void> setBrowserPage(
    String id, {
    required String url,
    String? title,
  }) async {
    final db = await database;
    await db.update(
      'browsers',
      {
        'url': url,
        if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
        'updated_at': isoUtc(DateTime.now()),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Append a committed navigation to [hostId]'s history.
  ///
  /// Reloading, or a page that redirects back to itself, must not stack the
  /// same URL up the suggestion list — an identical *consecutive* URL moves
  /// the existing row's clock instead of adding a second one.
  Future<void> recordBrowserVisit({
    required String hostId,
    required String url,
    String title = '',
  }) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    final db = await database;
    final now = isoUtc(DateTime.now());
    final latest = await db.query(
      'browser_history',
      where: 'host_id = ?',
      whereArgs: [hostId],
      orderBy: 'visited_at DESC, id DESC',
      limit: 1,
    );
    if (latest.isNotEmpty && latest.first['url'] == trimmed) {
      await db.update(
        'browser_history',
        {
          'visited_at': now,
          if (title.trim().isNotEmpty) 'title': title.trim(),
        },
        where: 'id = ?',
        whereArgs: [latest.first['id']],
      );
      return;
    }
    await db.insert('browser_history', {
      'host_id': hostId,
      'url': trimmed,
      'title': title.trim(),
      'visited_at': now,
    });
  }

  /// Newest-first history for one host, optionally filtered as the user types.
  ///
  /// One row per URL: the same page visited ten times is one suggestion.
  Future<List<BrowserVisit>> listBrowserHistory(
    String hostId, {
    String query = '',
    int limit = 50,
  }) async {
    final db = await database;
    final q = query.trim();
    final args = <Object?>[hostId];
    var where = 'host_id = ?';
    if (q.isNotEmpty) {
      where += ' AND (url LIKE ? OR title LIKE ?)';
      args
        ..add('%$q%')
        ..add('%$q%');
    }
    args.add(limit);
    // The bare `title`/`id` next to MAX(visited_at) are SQLite's documented
    // min/max special case: they come from the newest row of each group, so a
    // page whose title changed suggests the title it had last.
    final rows = await db.rawQuery(
      'SELECT id, host_id, url, title, MAX(visited_at) AS visited_at '
      'FROM browser_history WHERE $where '
      'GROUP BY url ORDER BY visited_at DESC LIMIT ?',
      args,
    );
    return rows.map(BrowserVisit.fromMap).toList();
  }

  Future<void> clearBrowserHistory(String hostId) async {
    final db = await database;
    await db.delete(
      'browser_history',
      where: 'host_id = ?',
      whereArgs: [hostId],
    );
  }
}
