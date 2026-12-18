import 'dart:io';

import 'package:agenthorde/services/adsm_version.dart';
import 'package:flutter_test/flutter_test.dart';

/// The app ships `host/adsm/` as assets and uploads it to a host only when the
/// host reports an older version than [kRequiredAdsmVersion]. So adding an RPC
/// to the daemon without bumping both numbers leaves every already-provisioned
/// host on the old code, answering the new method with -32601. That is exactly
/// how `chats.fork` shipped dead.
void main() {
  test('kRequiredAdsmVersion matches host/adsm/protocol.py', () {
    final source = File('host/adsm/protocol.py').readAsStringSync();
    final match = RegExp(
      r'''^VERSION\s*=\s*["']([^"']+)["']''',
      multiLine: true,
    ).firstMatch(source);
    expect(match, isNotNull, reason: 'no VERSION in host/adsm/protocol.py');
    expect(
      match!.group(1),
      kRequiredAdsmVersion,
      reason:
          'Bump host/adsm/protocol.py VERSION and kRequiredAdsmVersion '
          'together, or hosts never receive the new daemon.',
    );
  });

  /// Every ADSM module that exists on disk, as the three lists that have to
  /// agree about it should see it: the package's own `.py` files, minus the
  /// test modules, which are not shipped anywhere.
  Set<String> adsmModulesOnDisk() => Directory('host/adsm')
      .listSync()
      .whereType<File>()
      .map((f) => f.uri.pathSegments.last)
      .where((n) => n.endsWith('.py') && !n.startsWith('test_'))
      .toSet();

  Set<String> archonModulesOnDisk() => Directory('host/archon')
      .listSync()
      .whereType<File>()
      .map((f) => f.uri.pathSegments.last)
      .where((n) => n.endsWith('.py'))
      .toSet();

  /// The module names in one of install-adsm.sh's `*_MODULES=` declarations.
  Set<String> scriptModules(String variable) {
    final script = File('scripts/install-adsm.sh').readAsStringSync();
    final decl = RegExp('$variable="([^"]*)"').firstMatch(script);
    expect(
      decl,
      isNotNull,
      reason: 'no $variable="…" in scripts/install-adsm.sh',
    );
    return decl!
        .group(1)!
        .split(RegExp(r'\s+'))
        .where((s) => s.endsWith('.py'))
        .toSet();
  }

  test('every ADSM module is uploaded to the host', () {
    // pubspec assets put a module *in the app*; `_bundledAdsmFiles` is what
    // actually gets written to the host. A module in one list and not the
    // other imports fine on a developer machine and ImportErrors on every
    // provisioned host — and because the daemon dies on import, the symptom is
    // "the bridge won't open", not "a module is missing".
    final ssh = File('lib/services/ssh_service.dart').readAsStringSync();
    final block = RegExp(
      r'_bundledAdsmFiles = <String>\[(.*?)\]',
      dotAll: true,
    ).firstMatch(ssh);
    expect(block, isNotNull, reason: 'no _bundledAdsmFiles list');
    final uploaded = RegExp(
      r"'([\w]+\.py)'",
    ).allMatches(block!.group(1)!).map((m) => m.group(1)!).toSet();
    final onDisk = adsmModulesOnDisk();
    expect(
      onDisk.difference(uploaded),
      isEmpty,
      reason: 'add the new daemon module to _bundledAdsmFiles in ssh_service',
    );
    // The other direction matters too: `rootBundle.load` on a name that is not
    // there throws mid-upload, leaving the host with a half-written package.
    expect(
      uploaded.difference(onDisk),
      isEmpty,
      reason:
          '_bundledAdsmFiles names a module that no longer exists in '
          'host/adsm — the upload throws before it finishes',
    );
  });

  test('install-adsm.sh fetches every ADSM module', () {
    // The documented one-liner, and the app's own GitHub fallback when it
    // cannot upload from assets, both run this script. It names its modules by
    // hand, so it drifted to 10 of 14 — `adsm` then imports `diag`,
    // `transport`, `images` or `winproc`, raises ImportError, and
    // `ensure-running` reports a daemon that never started.
    final fetched = scriptModules('ADSM_MODULES');
    final onDisk = adsmModulesOnDisk();
    expect(
      onDisk.difference(fetched),
      isEmpty,
      reason:
          'scripts/install-adsm.sh does not fetch every host/adsm module, so '
          'the installed package cannot import',
    );
    expect(
      fetched.difference(onDisk),
      isEmpty,
      reason:
          'scripts/install-adsm.sh fetches a module that no longer exists — '
          '`curl -f` fails and the install aborts',
    );
  });

  test('install-adsm.sh fetches every Archon module', () {
    // Archon rides the same install. Its fetch loop tolerates a 404
    // (`|| warn`), so a module missing here does not abort the install — it
    // produces a host where `archon agents` answers "command not found", which
    // is exactly how Archon came to look like it simply did not work.
    final fetched = scriptModules('ARCHON_MODULES');
    final onDisk = archonModulesOnDisk();
    expect(
      onDisk.difference(fetched),
      isEmpty,
      reason: 'add the new Archon module to ARCHON_MODULES in install-adsm.sh',
    );
    expect(
      fetched.difference(onDisk),
      isEmpty,
      reason: 'ARCHON_MODULES names a module that no longer exists',
    );
  });

  test('every Archon module is uploaded to the host', () {
    // Being listed in the app's assets only puts a module *in the app*. The
    // upload has its own list, and a module missing from it reaches no host —
    // which is how Archon came to read its skill, run `archon agents` exactly
    // as told, and be answered with "command not found".
    final ssh = File('lib/services/ssh_service.dart').readAsStringSync();
    final block = RegExp(
      r'_bundledArchonFiles = <String>\[(.*?)\]',
      dotAll: true,
    ).firstMatch(ssh);
    expect(block, isNotNull, reason: 'no _bundledArchonFiles list');
    final uploaded = RegExp(
      r"'(\w+\.py)'",
    ).allMatches(block!.group(1)!).map((m) => m.group(1)).toSet();
    expect(
      archonModulesOnDisk().difference(uploaded),
      isEmpty,
      reason: 'add the new Archon module to _bundledArchonFiles in ssh_service',
    );
  });

  test('every Archon module is shipped too', () {
    // Archon rides the same upload as ADSM; a module left out of the assets
    // reaches no host, and the failure looks like Archon simply not working.
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final shipped = RegExp(
      r'host/archon/(\w+\.py)',
    ).allMatches(pubspec).map((m) => m.group(1)).toSet();
    expect(
      archonModulesOnDisk().difference(shipped),
      isEmpty,
      reason: 'add the new Archon module to pubspec.yaml assets',
    );
  });

  /// The method set the daemon answers, recorded against the VERSION that
  /// first answered it. Add a method and this map no longer describes the
  /// daemon, so the only way to make it true again is a new entry under a new
  /// VERSION — which is the bump that makes hosts actually receive the code.
  ///
  /// Keeping the numbers in sync is not enough on its own: `archon.relay`
  /// shipped while both sides read 0.7.2, so every host already at 0.7.2 was
  /// judged up to date and never got the daemon that could answer it. Archon
  /// then reported "no route", which reads as "no app is connected" rather
  /// than "this host is stale".
  const methodsByVersion = <String, List<String>>{
    // 0.7.19 stops a cancel from costing the conversation. Claude ACP drops
    // its session after `session/cancel`, and the host used to delete the
    // stored id too, so the next prompt opened `session/new` with
    // `resume=none` — one chat minted 72 blank sessions that way. The id now
    // survives the cancel and the re-open resumes it. Same bump carries the
    // child reaper onto macOS (it read /proc, which Darwin does not have, so
    // it silently kept every orphan), a reason on every `kill_agent` line,
    // and a stop to re-issuing a model switch the agent has already refused.
    // No new method — all behaviour, which is exactly why the version has to
    // move: hosts already on 0.7.18 would otherwise read as up to date.
    '0.7.19': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.fetch',
      'transcript.index',
      'transcript.pull',
      'transcript.sync',
    ],
    // 0.7.18 adds `transcript.index` / `transcript.fetch` so a device that
    // reconnects can diff message ids against the host and pull back only the
    // turns it missed while the bridge was down. `transcript.pull` could not
    // do it: it returns a byte-budgeted tail, so a longer gap stayed lost and
    // a shorter one re-shipped tool payloads the device already had.
    '0.7.18': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.fetch',
      'transcript.index',
      'transcript.pull',
      'transcript.sync',
    ],
    // 0.7.17 stops the idle reaper from stopping anything: it posts a notice
    // into the chat and leaves the agent running, because "idle" also
    // describes an agent waiting on a long job or driving subagents that
    // stream nothing. No new method — the notice rides the event stream as
    // `notice` and the reaper is maintenance, which is why the version had
    // to move. (0.7.16 was already deployed, so without the bump those hosts
    // keep the reaper that kills.)
    '0.7.17': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.pull',
      'transcript.sync',
    ],
    // 0.7.16 stops every other `adsm serve` on the account when a device
    // connects (and at start-up), after restarts on macOS left one daemon
    // per upgrade behind — each running its own idle reaper over the same
    // sessions. No new method; the sweep rides every connection and
    // `ensure-running`, which is why the version had to move.
    '0.7.16': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.pull',
      'transcript.sync',
    ],
    // 0.7.15 recognises the Claude adapter's own wording for a resume id it
    // no longer holds (`-32002 Resource not found`, session named only in the
    // payload), so the worker reopens the session and resends instead of
    // failing every prompt in that chat. No new method — the fix rides
    // `session.prompt`, which is why the version had to move.
    '0.7.15': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.pull',
      'transcript.sync',
    ],
    // 0.7.14 adds `lastEventAgeSec` to the agent snapshot — how long the
    // worker has produced nothing — so a device can show a `running` that
    // outlived its work as idle. No new method; the field rides
    // `agents.list`, which is why the version had to move.
    '0.7.14': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.pull',
      'transcript.sync',
    ],
    '0.7.13': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.pull',
      'transcript.sync',
    ],
    '0.7.12': [
      'agents.delete',
      'agents.ensure',
      'agents.list',
      'agents.stop',
      'archon.log',
      'archon.relay',
      'archon.reply',
      'archon.routes',
      'chats.fork',
      'chats.notify',
      'daemon.shutdown',
      'daemon.status',
      'ping',
      'schedules.delete',
      'schedules.list',
      'schedules.run_now',
      'schedules.upsert',
      'session.cancel',
      'session.prompt',
      'session.refresh_models',
      'session.respond_permission',
      'session.set_mode',
      'session.set_model',
      'session.subscribe',
      'transcript.pull',
      'transcript.sync',
    ],
  };

  test('the daemon RPC surface is pinned to the declared VERSION', () {
    final daemon = File('host/adsm/daemon.py').readAsStringSync();
    final actual = RegExp(
      r'''method == ["']([a-z_.]+)["']''',
    ).allMatches(daemon).map((m) => m.group(1)!).toSet();
    expect(actual, isNotEmpty, reason: 'no dispatch found in daemon.py');

    final pinned = methodsByVersion[kRequiredAdsmVersion];
    expect(
      pinned,
      isNotNull,
      reason:
          'No method list recorded for v$kRequiredAdsmVersion. The daemon RPC '
          'surface changed, so bump host/adsm/protocol.py VERSION and '
          'kRequiredAdsmVersion and record the new list here — otherwise every '
          'host already on the old version is treated as up to date and never '
          'receives the new daemon.',
    );
    expect(
      actual,
      pinned!.toSet(),
      reason:
          'The daemon answers a different set of methods than v'
          '$kRequiredAdsmVersion records. Bump the version and add a new '
          'entry to methodsByVersion; editing the current entry in place '
          'leaves provisioned hosts on a daemon that answers -32601.',
    );
  });

  test('every daemon RPC method is reachable from a bundled asset', () {
    // The daemon is only as deployable as the file list in pubspec.yaml.
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final shipped = RegExp(
      r'host/adsm/(\w+\.py)',
    ).allMatches(pubspec).map((m) => m.group(1)).toSet();
    expect(
      adsmModulesOnDisk().difference(shipped),
      isEmpty,
      reason: 'add the new daemon module to pubspec.yaml assets',
    );
  });
}
