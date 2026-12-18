import 'dart:convert';
import 'dart:io';

import 'package:agenthorde/services/remote_tool_installer.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// The shell AgentHorde runs on a host used to live in `r'''…'''` literals
/// inside `ssh_service.dart`. Moving it into `assets/host_scripts/` must not
/// change one byte of what reaches the host: several of these scripts *are*
/// incident fixes — the `[Pp]ython` pkill pattern that stopped leaving the old
/// daemon running, and the `~/.agentdock/adsm.build` write the whole
/// deployment gate reads back.
///
/// So every script is pinned by the sha256 of its rendered text. The hashes
/// below were captured from the Dart literals *before* the move, at
/// 522b156 (`git show 522b156:lib/services/ssh_service.dart`) — they are not
/// derived from the asset files, which is the whole point: regenerating one
/// has to be a deliberate act with a reason, not a `--update-goldens`.
///
/// Changing a script on purpose means changing its hash here in the same
/// commit, and saying why in the message.
void main() {
  final installer = RemoteToolInstaller.fromDisk();

  String sha(String text) => sha256.convert(utf8.encode(text)).toString();

  /// Each script's rendered text, with the parameters pinned here so the
  /// hash is reproducible, and the sha256 it had as a Dart literal.
  final golden = <String, ({Map<String, Object> params, String sha})>{
    'tmux_install.sh': (
      params: const {},
      sha: 'f12074829259d088aeb461592a98f8896ebba95ba955062c36207d9db6cbbe1c',
    ),
    'cursor_cli_install.sh': (
      params: const {},
      sha: 'd22bea1eaa6587801c9c01eac7dc2280b82b8e60efbd333ed678f252fe919ffb',
    ),
    'claude_acp_install.sh': (
      params: const {},
      sha: 'bce817da10f547da2f17f5229e6155b851a898ace27f6f3d4485c1deffeaeceb',
    ),
    'codex_acp_install.sh': (
      params: const {},
      sha: '940301b4065159e255b01de2eac065270d660b21aed52e160791febb5e4a8415',
    ),
    'agentdock_install_script.sh': (
      params: const {
        'url':
            'https://raw.githubusercontent.com/JafarBadour/AgentDock/main/'
            'scripts/claude-acp.sh',
      },
      sha: 'e100d5c33e5756d6370369b64f67471373fd3e30f68f1ed7dec867a9b29144d6',
    ),
    'adsm_stop.sh': (
      params: const {},
      sha: '84eb4f318bf0e876ade41de6f0ffe5063a9fbbbb7250b54cf41f503a98e886f9',
    ),
    'adsm_quick_ping.sh': (
      params: const {},
      sha: '8ad2a7d597c831a9533155845873a9487178c8e13cc39c932f4888445cad716a',
    ),
    'adsm_probe.sh': (
      params: const {},
      sha: '453c6c072bf8e6c9f27f9a0544d57e15233db4770c4d13d99fed360d958695e7',
    ),
    'adsm_ensure_running.sh': (
      params: const {},
      sha: '367f8f6c19b4759b97f477b629dad94bfbae126f2ab090db6bf37d1b69e8953b',
    ),
    'adsm_restart.sh': (
      params: const {},
      sha: '8cde308324562d246e630a95e6d0f136ceaa49be1a1767b20be8cdd909c9b46c',
    ),
    'adsm_restart_windows.sh': (
      params: const {},
      sha: 'd774b56241e0e985e0b58637762a2a3aa00299be7e670c6c6faf052bac3332eb',
    ),
    'adsm_status_windows.sh': (
      params: const {},
      sha: '5b18bcf0eda18bdc4cc07e44f222ca6a94a3d16c45bb0ab9f29b542f0ad03cfb',
    ),
    'agentdock_adsm_wrapper.sh': (
      params: const {},
      sha: 'b864cb993533d1670f00fdf49a6e11d1502e42a5475f6b66580ecf8438a51351',
    ),
    'archon_wrapper.sh': (
      params: const {},
      sha: '4daa91659fa964c8a5470805543f0cd0cb9096338d347ed2c1597ad515297b78',
    ),
  };

  group('moved host scripts are byte-identical', () {
    for (final entry in golden.entries) {
      test(entry.key, () async {
        final rendered = await installer.script(
          entry.key,
          params: entry.value.params,
        );
        expect(
          sha(rendered),
          entry.value.sha,
          reason:
              '${entry.key} no longer renders the bytes the Dart literal did. '
              'If that is intended, update the hash and say why; if not, the '
              'move changed the script.',
        );
      });
    }
  });

  test('every script in the asset directory is pinned', () {
    // A script nobody hashed is a script the next refactor can quietly
    // rewrite. Assets are shipped as a directory, so a new file needs no
    // pubspec change to reach a host — only this test notices.
    final onDisk = Directory(RemoteToolInstaller.assetDir)
        .listSync()
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .where((n) => n.endsWith('.sh') || n.endsWith('.ps1'))
        .toSet();
    expect(
      onDisk.difference(golden.keys.toSet()),
      isEmpty,
      reason: 'add the new host script to the golden map in this test',
    );
    expect(
      golden.keys.toSet().difference(onDisk),
      isEmpty,
      reason: 'the golden map names a script that is not in assets/',
    );
  });

  group('the fixes inside these scripts survived the move', () {
    test('the daemon restart still matches a capitalised Python', () async {
      // `[Pp]` so a host whose interpreter reports as `Python3` (macOS
      // framework builds, some conda shims) is matched too — the
      // lowercase-only pattern left the old daemon running and the new code
      // never took effect.
      for (final name in ['adsm_restart.sh', 'adsm_stop.sh']) {
        expect(
          await installer.script(name),
          contains(r"[Pp]ython[0-9.]* -m adsm serve"),
          reason: '$name lost the capitalised-Python pkill pattern',
        );
      }
    });

    test('the restart leaves the build file for the gate to read', () async {
      // `~/.agentdock/adsm.build` is what the next connect compares against
      // kAdsmPayloadDigest. The restart must not delete it, and the upload
      // writes it just before (see _recordBuildScript, still in Dart because
      // adsm_build_digest_test reads that call site).
      final restart = await installer.script('adsm_restart.sh');
      expect(restart, isNot(contains('adsm.build')));
      expect(restart, contains(r'rm -f "$HOME/.agentdock/adsm.sock"'));
    });

    test('the wrappers still prefer the newest Python 3', () async {
      // A host whose bare `python3` is 3.8 cannot run the daemon; the wrapper
      // walks 3.14 down and only falls back to `python3`.
      for (final name in ['agentdock_adsm_wrapper.sh', 'archon_wrapper.sh']) {
        final text = await installer.script(name);
        expect(text, startsWith('#!/usr/bin/env bash\n'));
        expect(text, contains('python3.14 python3.13'));
      }
    });
  });

  group('parameter substitution', () {
    test('a plain String is shell-quoted', () {
      expect(
        RemoteToolInstaller.render('run {{path}}', {
          'path': "a dir/with'quote",
        }),
        "run 'a dir/with'\\''quote'",
      );
    });

    test('ShellRaw is pasted verbatim', () {
      // The only legitimate uses: a bare integer inside a Python expression,
      // and a list of words each of which the caller already quoted.
      expect(
        RemoteToolInstaller.render('maxlen={{n}}', {'n': const ShellRaw('500')}),
        'maxlen=500',
      );
    });

    test('an unfilled placeholder is caught here, not on the host', () {
      expect(
        () => RemoteToolInstaller.render('curl {{url}}', const {}),
        throwsA(isA<StateError>()),
      );
    });
  });
}
