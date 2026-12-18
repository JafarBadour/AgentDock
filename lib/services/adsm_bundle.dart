import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// The Python the app ships to every host, and the digest of that payload.
///
/// One list, read by three things that used to each keep their own copy: the
/// upload in `ssh_service.dart`, the generator behind `adsm_build.g.dart`, and
/// the freshness test. A module in one copy and not another installs fine on
/// the machine that added it and ImportErrors on every provisioned host — and
/// because the daemon dies on import, the symptom is "the bridge won't open".

/// `host/adsm/*.py`, in import-dependency order (cosmetic; the digest sorts).
const kBundledAdsmFiles = <String>[
  '__init__.py',
  '__main__.py',
  'paths.py',
  'protocol.py',
  'diag.py',
  'worker.py',
  'agent_launch.py',
  'provider_capabilities.py',
  'daemon.py',
  'cli.py',
  'scheduler.py',
  'transcript.py',
  'process_hygiene.py',
  'images.py',
  'transport.py',
  'winproc.py',
];

/// Archon's package, uploaded beside ADSM.
///
/// Listing these in the app's assets only puts them *in the app*. Until they
/// are uploaded too, Archon reads its skill, runs `archon agents` as
/// instructed, and gets "command not found" — which is what happened.
const kBundledArchonFiles = <String>[
  '__init__.py',
  '__main__.py',
  'paths.py',
  'store.py',
  'triggers.py',
  'directory.py',
  'cli.py',
  'daemon.py',
];

/// Every shipped file as `<package>/<module>` — the key the upload writes
/// under `~/.local/share/agentdock/host/` and the name the digest covers.
List<String> bundledHostPayloadPaths() => [
  for (final name in kBundledAdsmFiles) 'adsm/$name',
  for (final name in kBundledArchonFiles) 'archon/$name',
];

/// The content digest of a payload, given each file's bytes by payload path.
///
/// Hashes a sorted `<path>␠<sha256-of-bytes>` manifest rather than the
/// concatenated bytes, so a rename or a moved file changes the digest even
/// when no byte of any file did, and the order files happen to be read in
/// cannot change the answer.
String adsmPayloadDigest(Map<String, List<int>> bytesByPath) {
  final manifest = StringBuffer();
  for (final path in bytesByPath.keys.toList()..sort()) {
    manifest
      ..write(path)
      ..write(' ')
      ..write(sha256.convert(bytesByPath[path]!).toString())
      ..write('\n');
  }
  return sha256.convert(utf8.encode(manifest.toString())).toString();
}

/// [adsmPayloadDigest] over `host/` on disk, for the generator and the test
/// that keeps the generated constant honest. Not used by the app, which
/// cannot see the repo — it reads the committed constant.
String adsmPayloadDigestFromDisk({String repoRoot = '.'}) {
  final bytes = <String, List<int>>{};
  for (final path in bundledHostPayloadPaths()) {
    final file = File('$repoRoot/host/$path');
    if (!file.existsSync()) {
      throw StateError(
        '$path is in the bundle list but missing from $repoRoot/host — the '
        'upload would throw mid-write and leave the host half-installed',
      );
    }
    bytes[path] = file.readAsBytesSync();
  }
  return adsmPayloadDigest(bytes);
}

/// The first 12 hex of a digest: what fits in a status row next to
/// "host build … / app …". Long enough that a collision is not a thing that
/// happens to anyone, short enough to read aloud over a call.
String shortAdsmBuild(String? digest) {
  if (digest == null || digest.isEmpty) return 'unknown';
  return digest.length <= 12 ? digest : digest.substring(0, 12);
}
