import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../data/secure/safe_log.dart';

/// The host key AgentHorde accepted for a host the first time it connected.
class SshHostKeyPin {
  const SshHostKeyPin({required this.keyType, required this.fingerprint});

  /// e.g. `ssh-ed25519`, `rsa-sha2-512`.
  final String keyType;

  /// OpenSSH-style `SHA256:<base64>`.
  final String fingerprint;

  Map<String, Object?> toJson() => {'type': keyType, 'fp': fingerprint};

  static SshHostKeyPin? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final type = raw['type'];
    final fp = raw['fp'];
    if (type is! String || fp is! String || fp.isEmpty) return null;
    return SshHostKeyPin(keyType: type, fingerprint: fp);
  }

  @override
  String toString() => '$keyType $fingerprint';
}

/// Where host-key pins live. Injected so the verify decision is testable
/// without SharedPreferences or a socket.
abstract class SshHostKeyStore {
  Future<SshHostKeyPin?> read(String hostId);

  Future<void> write(String hostId, SshHostKeyPin pin);

  Future<void> remove(String hostId);
}

/// Pins in SharedPreferences as one JSON map, cached in memory.
///
/// Deliberately not a SQLite table: a pin is device-local trust state, it must
/// never travel in a config backup, and it must be readable before the
/// database opens (the first connect of a cold start races it).
class SharedPreferencesSshHostKeyStore implements SshHostKeyStore {
  static const prefsKey = 'ssh_host_key_pins_v1';

  Map<String, SshHostKeyPin>? _cache;

  Future<Map<String, SshHostKeyPin>> _load() async {
    final cached = _cache;
    if (cached != null) return cached;
    final out = <String, SshHostKeyPin>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final e in decoded.entries) {
            final pin = SshHostKeyPin.fromJson(e.value);
            if (e.key is String && pin != null) out[e.key as String] = pin;
          }
        }
      }
    } catch (e) {
      // A corrupt blob must not lock the user out of every host; an empty map
      // re-pins on next connect instead.
      SafeLog.d('load ssh host key pins failed', e);
    }
    return _cache = out;
  }

  Future<void> _persist(Map<String, SshHostKeyPin> pins) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        prefsKey,
        jsonEncode(pins.map((k, v) => MapEntry(k, v.toJson()))),
      );
    } catch (e) {
      SafeLog.d('persist ssh host key pins failed', e);
    }
  }

  @override
  Future<SshHostKeyPin?> read(String hostId) async => (await _load())[hostId];

  @override
  Future<void> write(String hostId, SshHostKeyPin pin) async {
    final pins = await _load();
    pins[hostId] = pin;
    await _persist(pins);
  }

  @override
  Future<void> remove(String hostId) async {
    final pins = await _load();
    if (pins.remove(hostId) == null) return;
    await _persist(pins);
  }
}

/// An in-memory store, for tests and for a build with no SharedPreferences.
class InMemorySshHostKeyStore implements SshHostKeyStore {
  final Map<String, SshHostKeyPin> pins = {};

  @override
  Future<SshHostKeyPin?> read(String hostId) async => pins[hostId];

  @override
  Future<void> write(String hostId, SshHostKeyPin pin) async {
    pins[hostId] = pin;
  }

  @override
  Future<void> remove(String hostId) async {
    pins.remove(hostId);
  }
}

enum SshHostKeyDecision {
  /// Nothing was pinned for this host; the key was accepted and stored.
  pinned,

  /// Matches what was pinned on the first connect.
  matched,

  /// Differs from the pin — refuse the connection.
  mismatch,
}

/// The host presented a key that is not the one we pinned. Fatal: the password,
/// every command, and the transcript would otherwise go to whoever answered.
class SshHostKeyMismatchException implements Exception {
  SshHostKeyMismatchException({
    required this.hostLabel,
    required this.expected,
    required this.actual,
  });

  final String hostLabel;
  final SshHostKeyPin expected;
  final SshHostKeyPin actual;

  @override
  String toString() =>
      'Host key for $hostLabel changed — refusing to connect.\n'
      'Pinned:    ${expected.keyType} ${expected.fingerprint}\n'
      'Presented: ${actual.keyType} ${actual.fingerprint}\n'
      'If you rebuilt or moved this machine, open the host in Settings and '
      'tap "Reset host key"; otherwise something is impersonating it.';
}

/// Trust-on-first-use host-key verification.
///
/// dartssh2 treats a null `onVerifyHostKey` as "verified", so without this a
/// spoofed endpoint got the host password, every command, and the transcript.
/// Jump hosts go through [SshService.connect]/`_createClient` under their own
/// host id, so each one is pinned separately.
class SshHostKeyVerifier {
  SshHostKeyVerifier(this.store);

  final SshHostKeyStore store;

  Future<SshHostKeyDecision> decide({
    required String hostId,
    required String keyType,
    required String fingerprint,
  }) async {
    final presented = SshHostKeyPin(keyType: keyType, fingerprint: fingerprint);
    final pinned = await store.read(hostId);
    if (pinned == null) {
      await store.write(hostId, presented);
      return SshHostKeyDecision.pinned;
    }
    if (pinned.fingerprint == presented.fingerprint &&
        pinned.keyType == presented.keyType) {
      return SshHostKeyDecision.matched;
    }
    return SshHostKeyDecision.mismatch;
  }

  Future<SshHostKeyPin?> pinned(String hostId) => store.read(hostId);

  Future<void> clear(String hostId) => store.remove(hostId);
}
