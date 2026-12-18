import 'dart:convert';
import 'dart:io';

import '../data/local/app_database.dart';
import '../data/models/host.dart';
import '../data/models/mcp_server.dart';
import '../data/models/repo.dart';
import '../data/models/skill.dart';
import '../data/secure/safe_log.dart';
import 'local_host_bootstrap.dart';

/// Portable config backup (`.ag` = JSON). Never includes SSH keys or API keys.
class ConfigBackupService {
  ConfigBackupService(this._db);

  final AppDatabase _db;

  static const formatId = 'agent-dock';
  static const legacyFormatId = 'agentic-phone';
  static const formatVersion = 1;

  Future<Map<String, dynamic>> buildExportMap() async {
    final hosts = await _db.listHosts();
    final repos = await _db.listRepos();
    final mcps = await _db.listMcpServers();
    final links = await _db.listMcpHostLinks();
    final skills = await _db.listSkills();
    final skillLinks = await _db.listSkillHostLinks();

    return {
      'format': formatId,
      'version': formatVersion,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'hosts': hosts.map((h) => h.toMap()).toList(),
      'repos': repos.map((r) => r.toMap()).toList(),
      'mcpServers': mcps.map((m) {
        final map = Map<String, Object?>.from(m.toMap());
        // Never export env secrets — keep keys as empty placeholders if any.
        if (m.env.isNotEmpty) {
          map['env_json'] = jsonEncode(
            m.env.map((k, _) => MapEntry(k, '')),
          );
        }
        return map;
      }).toList(),
      'mcpHostLinks': links.map((l) {
        // Reset install status on other devices.
        return {
          'mcp_id': l.mcpId,
          'host_id': l.hostId,
          'enabled': l.enabled ? 1 : 0,
          'install_status': McpHostInstallStatus.pending.name,
          'install_detail': null,
        };
      }).toList(),
      'skills': skills.map((s) => s.toMap()).toList(),
      'skillHostLinks': skillLinks.map((l) {
        return {
          'skill_id': l.skillId,
          'host_id': l.hostId,
          'enabled': l.enabled ? 1 : 0,
          'install_status': SkillHostInstallStatus.pending.name,
          'install_detail': null,
          'targets_json': jsonEncode(
            l.targets.map((t) => t.name).toList(),
          ),
        };
      }).toList(),
    };
  }

  Future<String> exportToFile(String path) async {
    final map = await buildExportMap();
    final json = const JsonEncoder.withIndent('  ').convert(map);
    final file = File(path.endsWith('.ag') ? path : '$path.ag');
    await file.writeAsString(json, flush: true);
    return file.path;
  }

  /// Merge config from a `.ag` / JSON file. Does not touch secrets.
  Future<ConfigImportResult> importFromFile(String path) async {
    final raw = await File(path).readAsString();
    return importFromJson(raw);
  }

  Future<ConfigImportResult> importFromJson(String raw) async {
    late final Map<String, dynamic> root;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('Root must be a JSON object');
      }
      root = Map<String, dynamic>.from(decoded);
    } catch (e) {
      throw FormatException('Invalid .ag file: $e');
    }

    final format = root['format']?.toString();
    if (format != null && format != formatId && format != legacyFormatId) {
      throw FormatException('Unknown format "$format" (expected $formatId)');
    }

    var skipped = 0;

    /// Decode one row, counting (not throwing on) a bad one. A single
    /// malformed entry used to abort the whole import.
    T? parse<T>(Object? item, T Function(Map<String, Object?>) build) {
      if (item is! Map) {
        skipped++;
        return null;
      }
      try {
        return build(Map<String, Object?>.from(item));
      } catch (e) {
        skipped++;
        SafeLog.d('.ag row skipped', e);
        return null;
      }
    }

    final hosts = <Host>[];
    final hostsRaw = root['hosts'];
    if (hostsRaw is List) {
      for (final item in hostsRaw) {
        final host = parse(item, Host.fromMap);
        // "This Mac/PC" describes the exporting machine, not this one; the
        // local row is created by [ensureLocalThisComputerHost].
        if (host == null || host.id == kLocalThisComputerHostId) continue;
        hosts.add(host);
      }
      // Upsert jump hosts first: parents (no jump) before dependents.
      hosts.sort((a, b) {
        final aj = a.jumpHostId == null ? 0 : 1;
        final bj = b.jumpHostId == null ? 0 : 1;
        return aj.compareTo(bj);
      });
    }

    // Host ids that will exist after this import. Links naming anything else
    // (notably the deliberately skipped local-host row) would fail their
    // foreign key and, before the transaction, abort every later row.
    final knownHostIds = {
      for (final host in await _db.listHosts()) host.id,
      for (final host in hosts) host.id,
    };

    final repos = <Repo>[];
    final reposRaw = root['repos'];
    if (reposRaw is List) {
      for (final item in reposRaw) {
        final repo = parse(item, Repo.fromMap);
        if (repo == null) continue;
        // A Mac's `/Users/…` folder cannot exist on a Windows PC (and a
        // Windows `C:/…` folder cannot exist on a Mac).
        if (repo.hostId == kLocalThisComputerHostId &&
            !isLocalFolderPathForThisOs(repo.remotePath)) {
          continue;
        }
        if (!knownHostIds.contains(repo.hostId)) {
          skipped++;
          continue;
        }
        repos.add(repo);
      }
    }

    final mcps = <McpServer>[];
    final mcpsRaw = root['mcpServers'];
    if (mcpsRaw is List) {
      for (final item in mcpsRaw) {
        final mcp = parse(item, McpServer.fromMap);
        if (mcp == null) continue;
        final byName = await _db.findMcpServerByName(mcp.name);
        final existing = byName ?? await _db.getMcpServer(mcp.id);
        if (byName != null && byName.id != mcp.id) {
          // Keep the richer definition under the stable local id.
          final preferIncoming =
              ((mcp.url ?? '').trim().isNotEmpty ||
                  (mcp.command ?? '').trim().isNotEmpty) &&
              ((byName.url ?? '').trim().isEmpty &&
                  (byName.command ?? '').trim().isEmpty);
          mcps.add(
            preferIncoming
                ? McpServer(
                    id: byName.id,
                    name: mcp.name.trim(),
                    transport: mcp.transport,
                    command: mcp.command,
                    args: mcp.args,
                    url: mcp.url,
                    env: mergeEnv(local: byName.env, incoming: mcp.env),
                    createdAt: byName.createdAt,
                  )
                : McpServer(
                    id: byName.id,
                    name: byName.name,
                    transport: byName.transport,
                    command: byName.command,
                    args: byName.args,
                    url: byName.url,
                    env: mergeEnv(local: byName.env, incoming: mcp.env),
                    createdAt: byName.createdAt,
                  ),
          );
        } else {
          mcps.add(
            McpServer(
              id: mcp.id,
              name: mcp.name.trim(),
              transport: mcp.transport,
              command: mcp.command,
              args: mcp.args,
              url: mcp.url,
              env: mergeEnv(
                local: existing?.env ?? const {},
                incoming: mcp.env,
              ),
              createdAt: mcp.createdAt,
            ),
          );
        }
      }
    }

    final knownMcpIds = {
      for (final mcp in await _db.listMcpServers()) mcp.id,
      for (final mcp in mcps) mcp.id,
    };

    final links = <McpHostLink>[];
    final linksRaw = root['mcpHostLinks'];
    if (linksRaw is List) {
      for (final item in linksRaw) {
        final link = parse(item, McpHostLink.fromMap);
        if (link == null) continue;
        if (!knownHostIds.contains(link.hostId) ||
            !knownMcpIds.contains(link.mcpId)) {
          skipped++;
          continue;
        }
        links.add(link);
      }
    }

    final skills = <AgentSkill>[];
    final skillsRaw = root['skills'];
    if (skillsRaw is List) {
      for (final item in skillsRaw) {
        final skill = parse(item, AgentSkill.fromMap);
        if (skill == null) continue;
        final existing = await _db.findSkillByName(skill.name);
        if (existing != null && existing.id != skill.id) {
          final preferIncoming =
              skill.bodyMarkdown.trim().length >
              existing.bodyMarkdown.trim().length;
          skills.add(
            preferIncoming
                ? AgentSkill(
                    id: existing.id,
                    name: skill.name.trim(),
                    description: skill.description,
                    bodyMarkdown: skill.bodyMarkdown,
                    disableModelInvocation: skill.disableModelInvocation,
                    createdAt: existing.createdAt,
                  )
                : existing,
          );
        } else {
          skills.add(skill);
        }
      }
    }

    final knownSkillIds = {
      for (final skill in await _db.listSkills()) skill.id,
      for (final skill in skills) skill.id,
    };

    final skillLinks = <SkillHostLink>[];
    final skillLinksRaw = root['skillHostLinks'];
    if (skillLinksRaw is List) {
      for (final item in skillLinksRaw) {
        final link = parse(item, SkillHostLink.fromMap);
        if (link == null) continue;
        if (!knownHostIds.contains(link.hostId) ||
            !knownSkillIds.contains(link.skillId)) {
          skipped++;
          continue;
        }
        skillLinks.add(link);
      }
    }

    // All or nothing: a half-applied config is harder to recover from than no
    // import at all, and the user still has the file.
    await _db.withTransaction((txn) async {
      for (final host in hosts) {
        await _db.upsertHostIn(txn, host);
      }
      for (final repo in repos) {
        await _db.upsertRepoIn(txn, repo);
      }
      for (final mcp in mcps) {
        await _db.upsertMcpServerIn(txn, mcp);
      }
      for (final link in links) {
        await _db.upsertMcpHostLinkIn(txn, link);
      }
      for (final skill in skills) {
        await _db.upsertSkillIn(txn, skill);
      }
      for (final link in skillLinks) {
        await _db.upsertSkillHostLinkIn(txn, link);
      }
    });

    SafeLog.d(
      'Imported .ag hosts=${hosts.length} repos=${repos.length} '
      'mcps=${mcps.length} links=${links.length} skills=${skills.length} '
      'skillLinks=${skillLinks.length} skipped=$skipped',
    );
    return ConfigImportResult(
      hosts: hosts.length,
      repos: repos.length,
      mcpServers: mcps.length,
      mcpHostLinks: links.length,
      skills: skills.length,
      skillHostLinks: skillLinks.length,
      skipped: skipped,
    );
  }

  /// Fold an imported `env` map into what is already stored.
  ///
  /// Export scrubs every value to `''` (secrets must not travel in a `.ag`),
  /// and import used to write those blanks straight back — re-importing your
  /// own backup emptied every MCP token, and the next host toggle deployed the
  /// empty env. An incoming blank now means "no opinion": the local value
  /// stands, and only a non-empty incoming value overwrites it.
  static Map<String, String> mergeEnv({
    required Map<String, String> local,
    required Map<String, String> incoming,
  }) {
    final out = <String, String>{...local};
    for (final entry in incoming.entries) {
      if (entry.value.isNotEmpty || !out.containsKey(entry.key)) {
        out[entry.key] = entry.value;
      }
    }
    return out;
  }
}

class ConfigImportResult {
  const ConfigImportResult({
    required this.hosts,
    required this.repos,
    required this.mcpServers,
    required this.mcpHostLinks,
    this.skills = 0,
    this.skillHostLinks = 0,
    this.skipped = 0,
  });

  final int hosts;
  final int repos;
  final int mcpServers;
  final int mcpHostLinks;
  final int skills;
  final int skillHostLinks;

  /// Rows that could not be read, or that referenced something this device
  /// does not have. Reported so a partial file is not silently "imported".
  final int skipped;

  String get summary =>
      'Imported $hosts host(s), $repos repo(s), $mcpServers MCP(s), '
      '$mcpHostLinks MCP link(s), $skills skill(s), $skillHostLinks skill link(s)'
      '${skipped > 0 ? ', skipped $skipped entr${skipped == 1 ? 'y' : 'ies'}' : ''}. '
      'SSH keys are not included — add them in Settings.';
}
