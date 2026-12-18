import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// `scripts/install-adsm.sh` is the documented one-liner *and* the in-app
/// fallback when a build ships without ADSM assets. It fetched 10 of the 14
/// modules, so `python3 -m adsm` died on an ImportError the moment it was
/// used — exactly when nothing else is available to fall back to.
void main() {
  final script = File('scripts/install-adsm.sh').readAsStringSync();
  final ssh = File('lib/services/ssh_service.dart').readAsStringSync();

  Set<String> dartList(String name) {
    final block = RegExp(
      '$name = <String>\\[(.*?)\\]',
      dotAll: true,
    ).firstMatch(ssh);
    expect(block, isNotNull, reason: 'no $name list in ssh_service.dart');
    return RegExp(r"'([\w.]+\.py)'")
        .allMatches(block!.group(1)!)
        .map((m) => m.group(1)!)
        .toSet();
  }

  Set<String> shellList(String variable) {
    final match = RegExp('^$variable="([^"]*)"', multiLine: true)
        .firstMatch(script);
    expect(match, isNotNull, reason: 'no $variable in install-adsm.sh');
    return match!.group(1)!.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toSet();
  }

  test('the script fetches every module the app uploads', () {
    expect(shellList('ADSM_MODULES'), dartList('_bundledAdsmFiles'));
  });

  test('the script fetches the archon package too', () {
    // The wrapper puts `$SHARE/host` on PYTHONPATH for both packages; without
    // archon, its skill runs `archon agents` and gets "command not found".
    expect(shellList('ARCHON_MODULES'), dartList('_bundledArchonFiles'));
  });

  test('every fetched module exists in host/', () {
    for (final name in shellList('ADSM_MODULES')) {
      expect(
        File('host/adsm/$name').existsSync(),
        isTrue,
        reason: 'install-adsm.sh fetches adsm/$name, which does not exist',
      );
    }
    for (final name in shellList('ARCHON_MODULES')) {
      expect(
        File('host/archon/$name').existsSync(),
        isTrue,
        reason: 'install-adsm.sh fetches archon/$name, which does not exist',
      );
    }
  });

  test('the daemon pkill pattern matches a capitalised interpreter', () {
    // `[p]ython` missed `Python3` (macOS framework builds, some conda shims),
    // leaving the old daemon running so the new code never took effect.
    expect(script, isNot(contains('[p]ython')));
    expect(script, contains('[Pp]ython'));
  });

  test('the install verifies the package imports before claiming success', () {
    expect(script, contains('import adsm.daemon'));
  });
}
