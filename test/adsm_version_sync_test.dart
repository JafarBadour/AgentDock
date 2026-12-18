import 'dart:io';

import 'package:agenthorde/services/adsm_bundle.dart';
import 'package:agenthorde/services/adsm_version.dart';
import 'package:flutter_test/flutter_test.dart';

/// The app ships `host/adsm/` + `host/archon/` as assets and uploads them to a
/// host when the host's reported `build` differs from `kAdsmPayloadDigest`
/// (see `test/adsm_build_digest_test.dart`, which is the deployment gate).
/// What is left here is everything the digest cannot see: that the lists
/// naming the files agree with each other and with disk, that the two version
/// numbers still match, and that the RPC surface and the client agree about
/// which methods exist.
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
          'together. The deployment gate no longer reads these numbers, but '
          'every "host has 0.7.x, this app needs 0.7.y" message does, and a '
          'host that reports a version this app has never heard of is the one '
          'state nothing else notices.',
    );
  });

  test('the wire generation agrees across the two sides', () {
    // Not a deployment gate — the digest is. This exists so the next genuine
    // protocol break has a mechanism that is not "bump VERSION and hope", and
    // so the two constants cannot drift silently in the meantime.
    final source = File('host/adsm/protocol.py').readAsStringSync();
    final match = RegExp(
      r'^WIRE\s*=\s*(\d+)',
      multiLine: true,
    ).firstMatch(source);
    expect(match, isNotNull, reason: 'no WIRE in host/adsm/protocol.py');
    expect(
      int.parse(match!.group(1)!),
      kRequiredAdsmWire,
      reason:
          'host/adsm/protocol.py WIRE and kRequiredAdsmWire must move '
          'together — a one-sided bump either strands every host or claims '
          'compatibility the daemon does not have.',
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
    // pubspec assets put a module *in the app*; `kBundledAdsmFiles` is what
    // actually gets written to the host. A module in one list and not the
    // other imports fine on a developer machine and ImportErrors on every
    // provisioned host — and because the daemon dies on import, the symptom is
    // "the bridge won't open", not "a module is missing".
    final uploaded = kBundledAdsmFiles.toSet();
    final onDisk = adsmModulesOnDisk();
    expect(
      onDisk.difference(uploaded),
      isEmpty,
      reason: 'add the new daemon module to kBundledAdsmFiles in adsm_bundle',
    );
    // The other direction matters too: `rootBundle.load` on a name that is not
    // there throws mid-upload, leaving the host with a half-written package.
    expect(
      uploaded.difference(onDisk),
      isEmpty,
      reason:
          'kBundledAdsmFiles names a module that no longer exists in '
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
    expect(
      archonModulesOnDisk().difference(kBundledArchonFiles.toSet()),
      isEmpty,
      reason: 'add the new Archon module to kBundledArchonFiles in adsm_bundle',
    );
    expect(
      kBundledArchonFiles.toSet().difference(archonModulesOnDisk()),
      isEmpty,
      reason:
          'kBundledArchonFiles names a module that no longer exists in '
          'host/archon — the upload throws before it finishes',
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

  /// Everything `daemon.py` answers, read off its dispatch chain.
  Set<String> dispatchedMethods() {
    final daemon = File('host/adsm/daemon.py').readAsStringSync();
    final found = RegExp(
      r'''method == ["']([a-z_.]+)["']''',
    ).allMatches(daemon).map((m) => m.group(1)!).toSet();
    expect(found, isNotEmpty, reason: 'no dispatch found in daemon.py');
    // The chunk reassembly arm compares against the constant, not a literal.
    if (daemon.contains('protocol.CHUNK_METHOD')) {
      final protocol = File('host/adsm/protocol.py').readAsStringSync();
      final chunk = RegExp(
        r'''^CHUNK_METHOD\s*=\s*["']([^"']+)["']''',
        multiLine: true,
      ).firstMatch(protocol);
      expect(chunk, isNotNull, reason: 'no CHUNK_METHOD in protocol.py');
      found.add(chunk!.group(1)!);
    }
    return found;
  }

  /// Names that look like a method in Dart but never reach the socket.
  ///
  /// `AdsmClient` pushes `{'method': 'closed'}` into its own broadcast stream
  /// so borrowers learn the bridge went away — an in-process event that
  /// happens to share the envelope's shape.
  const localOnlyMethods = <String>{'closed'};

  /// Every method name the app sends, in both shapes that reach the daemon:
  /// `request('x', …)` through `AdsmClient`, and a hand-built NDJSON line
  /// (`'method': 'x'`) piped over SSH, which is how `agents.delete` goes out.
  Set<String> methodsSentFromDart() {
    final sent = <String>{};
    for (final file in Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      final source = file.readAsStringSync();
      for (final pattern in [
        RegExp(r"""request\(\s*'([a-z_.]+)'""", dotAll: true),
        RegExp(r"""'method'\s*:\s*'([a-z_.]+)'"""),
      ]) {
        sent.addAll(pattern.allMatches(source).map((m) => m.group(1)!));
      }
    }
    sent.removeAll(localOnlyMethods);
    expect(
      sent,
      isNotEmpty,
      reason: 'no ADSM call sites found under lib/ — the pattern drifted',
    );
    return sent;
  }

  /// Methods `daemon.py` dispatches that deliberately have no caller.
  ///
  /// These two tests replace a 280-line `methodsByVersion` map that pinned the
  /// method *names* against each VERSION. It could only ever catch a new
  /// method, and every real incident was behaviour-only: 0.7.16/17 and
  /// 0.7.18/19 were identical hand-copied lists, so four fixes passed the test
  /// and reached nobody. Deployment is the digest's job now
  /// (`adsm_build_digest_test.dart`); what is still worth asserting is that
  /// the two sides agree about which methods exist at all — in both
  /// directions, because a handler nobody calls is as invisible as a call
  /// nobody handles, and the version map could tell neither.
  const unreachableMethods = <String, String>{
    // The app deletes agents (`agents.delete`, as a raw RPC line in
    // agentdock_service) and cancels turns (`session.cancel`); nothing sends
    // `agents.stop`. The handler stays as the stop half of
    // `_stop(delete: false)`, but no shipped caller reaches it.
    'agents.stop': 'no client sends it; the app uses agents.delete',
  };

  test('every method the daemon dispatches has a caller', () {
    final sentFromDart = methodsSentFromDart();
    // Archon's CLI and ADSM's own CLI speak the same socket, so `archon.relay`,
    // `archon.routes` and `daemon.shutdown` are host-initiated: "has a caller"
    // has to mean either side of the wire.
    final hostCallers = [
      'host/archon/cli.py',
      'host/adsm/cli.py',
    ].map((p) => File(p).readAsStringSync()).join('\n');

    final orphans = dispatchedMethods()
        .where((m) => !sentFromDart.contains(m))
        .where((m) => !hostCallers.contains('"$m"'))
        .where((m) => !unreachableMethods.containsKey(m))
        .toSet();
    expect(
      orphans,
      isEmpty,
      reason:
          'daemon.py answers these methods and nothing calls them. Wire up '
          'the client, delete the handler, or record it in '
          'unreachableMethods with the reason.',
    );
  });

  test('every method the app sends has a daemon handler', () {
    // The `chats.fork` failure, from the other end: the app sends a method
    // the host answers with -32601, and the feature reads as broken rather
    // than absent.
    expect(
      methodsSentFromDart().difference(dispatchedMethods()),
      isEmpty,
      reason:
          'the app sends a method no daemon handler answers. Add the handler '
          'to daemon.py (and regenerate the payload digest, so provisioned '
          'hosts actually receive it).',
    );
  });

  test('unreachableMethods carries no stale entries', () {
    // A list of exceptions that is not itself checked becomes the next
    // methodsByVersion.
    final sentFromDart = methodsSentFromDart();
    for (final entry in unreachableMethods.entries) {
      expect(
        sentFromDart.contains(entry.key),
        isFalse,
        reason:
            '${entry.key} is called from lib/ now — drop it from '
            'unreachableMethods ("${entry.value}" no longer holds)',
      );
    }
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
