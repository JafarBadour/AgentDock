// Regenerates lib/services/adsm_build.g.dart.
//
//   dart run tool/gen_adsm_build.dart
//
// Why this exists: the app uploads `host/` to a host only when the host looks
// stale, and "stale" used to mean "reports a VERSION older than
// kRequiredAdsmVersion". A behaviour-only change leaves the version alone
// unless someone remembers to bump it, so four fixes shipped on 2026-12-18
// to hosts that already read 0.7.19 and never received any of them. A digest
// over the bytes that are actually uploaded cannot be forgotten: change any
// shipped `.py` and the constant below has to move, and every host whose
// recorded build differs gets the upload.

import 'dart:io';

import 'package:agenthorde/services/adsm_bundle.dart';

const _outPath = 'lib/services/adsm_build.g.dart';

void main(List<String> args) {
  final root = args.isEmpty ? '.' : args.first;
  if (!Directory('$root/host/adsm').existsSync()) {
    stderr.writeln(
      'No $root/host/adsm — run this from the repo root, or pass the root as '
      'the first argument.',
    );
    exitCode = 2;
    return;
  }

  final digest = adsmPayloadDigestFromDisk(repoRoot: root);
  final out = File('$root/$_outPath');
  final next = _render(digest);
  final prev = out.existsSync() ? out.readAsStringSync() : null;
  if (prev == next) {
    stdout.writeln('$_outPath already at ${shortAdsmBuild(digest)}');
    return;
  }
  out.writeAsStringSync(next);
  stdout.writeln('$_outPath → ${shortAdsmBuild(digest)} (full: $digest)');
}

String _render(String digest) =>
    '''
// GENERATED — do not edit by hand.
//
// Run `dart run tool/gen_adsm_build.dart` after changing anything under
// `host/adsm/` or `host/archon/`, or after adding a module to
// `kBundledAdsmFiles` / `kBundledArchonFiles`.
// `test/adsm_build_digest_test.dart` fails the suite when this file is stale.

/// sha256 over the sorted `<path> <sha256(bytes)>` manifest of every file the
/// app uploads to a host (see `adsmPayloadDigest`).
///
/// The app writes this to `~/.agentdock/adsm.build` as part of the upload, the
/// daemon reports it back as `build`, and `ensureAdsm` uploads whenever the two
/// differ. Unlike `VERSION`, it cannot be right by accident.
const String kAdsmPayloadDigest =
    '$digest';

/// [kAdsmPayloadDigest] trimmed to what a status row can show.
const String kAdsmPayloadDigestShort = '${shortAdsmBuild(digest)}';
''';
