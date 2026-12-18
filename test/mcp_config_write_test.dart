import 'dart:convert';

import 'package:agenthorde/data/local/app_database.dart';
import 'package:agenthorde/data/models/host.dart';
import 'package:agenthorde/data/models/mcp_server.dart';
import 'package:agenthorde/services/mcp_deploy_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Scripted shell: answers reads from [files], records every command.
class _FakeShell {
  _FakeShell(this.files);

  final Map<String, String> files;
  final List<String> commands = [];

  /// Set to throw on the next `cat` of this path (slow / huge file).
  String? failReadOf;

  Future<String> call(Host host, String command) async {
    commands.add(command);
    if (command.contains(r'printf %s "$HOME"')) return '/home/u';
    final cat = RegExp(r"cat '([^']+)'").firstMatch(command);
    if (cat != null) {
      final path = cat.group(1)!;
      if (path == failReadOf) {
        throw Exception('read timed out');
      }
      return files[path] ?? '';
    }
    final write = RegExp(
      r"base64 -d > '([^']+)' && mv -f '[^']+' '([^']+)'",
    ).firstMatch(command);
    if (write != null) {
      final b64 = RegExp(r"printf %s '([^']+)'").firstMatch(command)!.group(1)!;
      files[write.group(2)!] = utf8.decode(base64Decode(b64));
      return '';
    }
    return '';
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late AppDatabase db;
  final host = Host(
    id: 'h1',
    alias: 'box',
    hostname: 'box.example',
    username: 'u',
    port: 22,
    createdAt: DateTime(2026),
  );
  final mcp = McpServer(
    id: 'm1',
    name: 'veena',
    transport: McpTransport.http,
    url: 'https://mcp.example/sse',
    createdAt: DateTime(2026),
  );

  setUp(() async {
    db = AppDatabase(overridePath: inMemoryDatabasePath);
    await db.upsertHost(host);
    await db.upsertMcpServer(mcp);
  });

  test('an unreadable ~/.claude.json is never rewritten', () async {
    final shell = _FakeShell({
      '/home/u/.claude.json': '{"projects":{"/work":{"history":[1,2,3]}}}',
    })..failReadOf = '/home/u/.claude.json';
    final deploy = McpDeployService.withExec(db, shell.call);

    final link = await deploy.deployToHost(mcp: mcp, host: host);

    expect(link.installStatus, McpHostInstallStatus.failed);
    // The user's projects / history survive a read that timed out.
    expect(
      shell.files['/home/u/.claude.json'],
      '{"projects":{"/work":{"history":[1,2,3]}}}',
    );
  });

  test('garbage in a host config aborts instead of replacing it', () async {
    final shell = _FakeShell({'/home/u/.claude.json': 'not json at all'});
    final deploy = McpDeployService.withExec(db, shell.call);

    final link = await deploy.deployToHost(mcp: mcp, host: host);

    expect(link.installStatus, McpHostInstallStatus.failed);
    expect(shell.files['/home/u/.claude.json'], 'not json at all');
  });

  test('a good config is merged, written 0700 via a temp file', () async {
    final shell = _FakeShell({
      '/home/u/.claude.json': '{"projects":{"/work":{}},"mcpServers":{}}',
    });
    final deploy = McpDeployService.withExec(db, shell.call);

    await deploy.deployToHost(mcp: mcp, host: host);

    final written =
        jsonDecode(shell.files['/home/u/.claude.json']!) as Map<String, dynamic>;
    expect(written['projects'], isNotEmpty);
    expect((written['mcpServers'] as Map).keys, contains('veena'));

    final writes = shell.commands.where((c) => c.contains('base64 -d'));
    expect(writes, isNotEmpty);
    for (final command in writes) {
      expect(command, startsWith('umask 077;'));
      expect(command, contains('mv -f'));
    }
  });
}
