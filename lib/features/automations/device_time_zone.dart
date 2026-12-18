import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../data/secure/safe_log.dart';

/// The device's IANA time zone (`Europe/Amsterdam`), or null if it will not say.
///
/// Schedules carry this to the host so a daily job fires at the user's 09:00
/// rather than the host's. `DateTime.timeZoneName` is no use here — it answers
/// `CET`, which no scheduler can resolve to a zone with DST rules.
abstract final class DeviceTimeZone {
  static String? _cached;
  static bool _resolved = false;

  /// Overrides detection (tests, and a future Settings override).
  @visibleForTesting
  static set override(String? zone) {
    _cached = zone;
    _resolved = true;
  }

  static String? get cached => _cached;

  static Future<String?> resolve() async {
    if (_resolved) return _cached;
    _resolved = true;
    _cached = await _detect();
    if (_cached != null) {
      SafeLog.event('device.timezone', fields: {'zone': _cached});
    }
    return _cached;
  }

  static final _ianaRe = RegExp(r'^[A-Za-z]+(?:/[A-Za-z0-9_+\-]+){1,2}$');

  static bool looksIana(String? value) {
    if (value == null) return false;
    final trimmed = value.trim();
    return trimmed.length <= 64 && _ianaRe.hasMatch(trimmed);
  }

  static Future<String?> _detect() async {
    if (kIsWeb) return null;
    try {
      final env = Platform.environment['TZ'];
      if (looksIana(env)) return env!.trim();

      // macOS / Linux: /etc/localtime points into the zoneinfo database.
      if (Platform.isMacOS || Platform.isLinux || Platform.isAndroid) {
        final link = Link('/etc/localtime');
        if (await link.exists()) {
          final target = await link.target();
          final marker = target.indexOf('zoneinfo/');
          if (marker >= 0) {
            final zone = target.substring(marker + 'zoneinfo/'.length);
            if (looksIana(zone)) return zone;
          }
        }
      }

      // Android keeps it in a system property; /etc/localtime is a copy there.
      if (Platform.isAndroid) {
        final result = await Process.run('getprop', [
          'persist.sys.timezone',
        ]).timeout(const Duration(seconds: 2));
        final zone = '${result.stdout}'.trim();
        if (looksIana(zone)) return zone;
      }
    } catch (e) {
      // No zone is better than a wrong one: the host falls back to its own.
      SafeLog.d('device time zone lookup failed', e);
    }
    return null;
  }
}
