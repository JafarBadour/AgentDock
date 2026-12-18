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
