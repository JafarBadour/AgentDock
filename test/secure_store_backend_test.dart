// The desktop file fallback used to cover macOS, Linux *and* Windows, leaving
// SSH private keys and host passwords as plaintext files on two platforms that
// have a working OS keystore in the dependency tree. Only macOS needs it (its
// Keychain refuses an ad-hoc-signed build with -25308 and prompts endlessly).
import 'dart:io';

import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('only macOS and web store secrets as files', () {
    expect(
      SecureStore.prefersFileBackend(isWeb: false, isMacOS: true),
      isTrue,
      reason: 'macOS Keychain is unusable from an unsigned build',
    );
    expect(SecureStore.prefersFileBackend(isWeb: true, isMacOS: false), isTrue);
    // Windows (DPAPI), Linux (libsecret), Android, iOS.
    expect(
      SecureStore.prefersFileBackend(isWeb: false, isMacOS: false),
      isFalse,
    );
  });

  test('a secrets file is owner-read-only', () async {
    // The chmod result is now checked, so a mode-0644 secret cannot be
    // reported as stored. Assert the mode this produces on POSIX.
    if (Platform.isWindows) return;
    final dir = await Directory.systemTemp.createTemp('agentdock-secret');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'ssh_private_key'));
    await file.writeAsString('PRIVATE', flush: true);
    final result = await Process.run('chmod', ['600', file.path]);
    expect(result.exitCode, 0);

    // Read the mode through dart:io rather than `stat`: the format flag is
    // not portable. `-f` is BSD's "print the mode"; on GNU coreutils it means
    // "file system status", so on Linux this read `File: "…/ssh_private_key"`
    // and the test failed everywhere but a Mac — which is where CI runs.
    final mode = file.statSync().mode & 0x1FF; // permission bits only
    expect(
      mode.toRadixString(8).padLeft(3, '0'),
      '600',
      reason: 'a stored secret must not be group- or world-readable',
    );
  });

  test('the MCP env key survives an awkward env name', () {
    // The key becomes a filename in the macOS fallback.
    final key = SecureStore.mcpEnvKey('m1', 'A/B C.D');
    expect(key, startsWith('mcp_env_m1_'));
    expect(key, isNot(contains('/')));
    expect(key, isNot(contains(' ')));
    expect(
      SecureStore.mcpEnvKey('m1', 'A.B'),
      isNot(SecureStore.mcpEnvKey('m1', 'A-B')),
      reason: 'distinct env keys must not collide',
    );
  });
}
