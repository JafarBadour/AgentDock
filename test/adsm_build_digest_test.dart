import 'dart:io';

import 'package:agenthorde/services/adsm_build.g.dart';
import 'package:agenthorde/services/adsm_bundle.dart';
import 'package:agenthorde/services/adsm_version.dart';
import 'package:flutter_test/flutter_test.dart';

/// The deployment gate reads [kAdsmPayloadDigest], not `host/`. A stale
/// constant therefore means every provisioned host is judged up to date while
/// running the previous daemon — the failure mode that shipped four
/// behaviour-only fixes to nobody on 2026-12-18. This test is the only thing
/// that notices, and `flutter test` runs in CI, so it is the gate.
void main() {
  test('lib/services/adsm_build.g.dart matches host/ on disk', () {
    expect(
      adsmPayloadDigestFromDisk(),
      kAdsmPayloadDigest,
      reason:
          'host/adsm or host/archon changed since adsm_build.g.dart was '
          'generated. Run `dart run tool/gen_adsm_build.dart` and commit the '
          'result — until you do, every host already running ADSM is treated '
          'as up to date and never receives this change.',
    );
  });

  test('the short form is the first 12 hex of the full digest', () {
    expect(kAdsmPayloadDigestShort, shortAdsmBuild(kAdsmPayloadDigest));
    expect(kAdsmPayloadDigest, hasLength(64));
  });

  test('the digest covers a file rename with identical content', () {
    // Hashing concatenated bytes would miss this: moving `daemon.py`'s
    // contents to another module leaves the byte stream identical while
    // changing what the host imports.
    final bytes = {
      'adsm/a.py': [1, 2, 3],
      'adsm/b.py': [4, 5],
    };
    final renamed = {
      'adsm/a.py': [4, 5],
      'adsm/b.py': [1, 2, 3],
    };
    expect(adsmPayloadDigest(bytes), isNot(adsmPayloadDigest(renamed)));
  });

  test('the digest does not depend on read order', () {
    final a = <String, List<int>>{
      'adsm/a.py': [1],
      'adsm/b.py': [2],
    };
    final b = <String, List<int>>{
      'adsm/b.py': [2],
      'adsm/a.py': [1],
    };
    expect(adsmPayloadDigest(a), adsmPayloadDigest(b));
  });

  group('the gate', () {
    // One case per host the field can produce. The middle one is the whole
    // reason this exists: same release, different bytes, and the version gate
    // called it up to date.
    test('a host reporting this exact build is left alone', () {
      expect(adsmBuildMatches(kAdsmPayloadDigest), isTrue);
    });

    test('a host at a different build is replaced', () {
      expect(adsmBuildMatches('0' * 64), isFalse);
    });

    test('a host that reports no build at all is replaced', () {
      // A daemon installed by scripts/install-adsm.sh, or one too old to know
      // about `build`. Fresh hosts land here too: nothing to report.
      expect(adsmBuildMatches(null), isFalse);
      expect(adsmBuildMatches(''), isFalse);
    });

    test('a host reporting a version string instead of a digest is replaced', () {
      // The daemon falls back to VERSION when ~/.agentdock/adsm.build is
      // absent, which must never read as "mine".
      expect(adsmBuildMatches(kRequiredAdsmVersion), isFalse);
    });

    test('the version comparison is untouched and still messages', () {
      // Kept for the human line and the host-ahead warning, not the gate.
      expect(adsmVersionMeets(kRequiredAdsmVersion, kRequiredAdsmVersion), isTrue);
      expect(adsmVersionAhead('9.9.9'), isTrue);
    });

    test('the wire comparison reads a missing wire as the legacy one', () {
      // Nothing gates on this yet — it is the mechanism for the next genuine
      // protocol break, so that break does not have to be a VERSION bump
      // everybody has to remember.
      expect(adsmWireMeets(null), isFalse);
      expect(adsmWireMeets(null, kLegacyAdsmWire), isTrue);
      expect(adsmWireMeets(kRequiredAdsmWire), isTrue);
      expect(adsmWireMeets(kRequiredAdsmWire + 1), isTrue);
      expect(adsmWireMeets(kRequiredAdsmWire, kRequiredAdsmWire + 1), isFalse);
    });
  });

  test('the upload records the digest where the daemon reads it', () {
    // Everything above is arithmetic; this is the one link that makes it a
    // deployment gate. If the upload stops writing the file, every host reads
    // as "no build" and gets re-uploaded on every single connect.
    final ssh = File('lib/services/ssh_service.dart').readAsStringSync();
    expect(ssh, contains(r'$HOME/.agentdock/adsm.build'));
    expect(ssh, contains('kAdsmPayloadDigest'));
    // …and the daemon has to look in the same place.
    expect(
      File('host/adsm/paths.py').readAsStringSync(),
      contains('adsm.build'),
    );
  });

  test('every bundled path exists in host/', () {
    for (final path in bundledHostPayloadPaths()) {
      expect(
        File('host/$path').existsSync(),
        isTrue,
        reason:
            'host/$path is in the bundle list but not on disk — the upload '
            'throws partway through and leaves the host half-installed',
      );
    }
  });
}
