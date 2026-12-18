import 'adsm_build.g.dart';

/// ADSM release this app build ships.
///
/// Keep in sync with `host/adsm/protocol.py` `VERSION`. This is *not* the
/// deployment gate any more — [kAdsmPayloadDigest] is (see
/// [adsmBuildMatches]). `VERSION` names a release for humans: the
/// "host has 0.7.x, this app needs 0.7.y" message, [adsmVersionAhead], and
/// feature gates like [adsmSupportsWireChunks] that have to reason about
/// daemons older than the digest scheme itself.
const String kRequiredAdsmVersion = '0.7.20';

/// Wire-format generation this app speaks.
///
/// Bumped only for a genuine protocol break — a framing change, or a field
/// whose meaning flips — not for new methods or new reply fields, which stay
/// backward compatible and are handled by the content digest re-uploading the
/// daemon. 1 is every daemon that predates the constant (they report no
/// `wire` at all); 2 is the NDJSON + `rpc.chunk` wire as it stands.
const int kRequiredAdsmWire = 2;

/// What a daemon that does not report `wire` is assumed to speak.
const int kLegacyAdsmWire = 1;

/// Whether the host reports at least [required] wire generation, treating a
/// daemon that reports none as [kLegacyAdsmWire].
///
/// Nothing calls this as a gate, on purpose: no break has happened, and the
/// content digest already replaces any daemon that is not this build's. It
/// exists so the *next* genuine break has a mechanism that is not "bump
/// VERSION and hope every host notices".
bool adsmWireMeets(int? hostWire, [int required = kRequiredAdsmWire]) =>
    (hostWire ?? kLegacyAdsmWire) >= required;

/// Whether the daemon on the host was built from exactly the bytes this app
/// ships.
///
/// This is the deployment gate. `VERSION` could only ever say "a release at
/// least this new", so two daemons both claiming `0.7.19` could be different
/// code — which is how four behaviour-only fixes reached no host on
/// 2026-12-18 — and a host whose `~/.agentdock/adsm.build` was hand-edited
/// stayed "up to date" forever. A digest mismatch, or a host too old to report
/// one, means upload.
bool adsmBuildMatches(String? hostBuild) =>
    hostBuild != null && hostBuild.isNotEmpty && hostBuild == kAdsmPayloadDigest;

/// Compare dotted versions (`1.2.3`). Returns negative / zero / positive like
/// `Comparable.compare`. Missing / empty versions sort as older than anything.
int compareAdsmVersions(String? a, String? b) {
  List<int> parts(String? v) {
    if (v == null || v.isEmpty) return const [0, 0, 0];
    final out = v.split('.').map((p) => int.tryParse(p) ?? 0).toList();
    while (out.length < 3) {
      out.add(0);
    }
    return out.take(3).toList();
  }

  final pa = parts(a);
  final pb = parts(b);
  for (var i = 0; i < 3; i++) {
    final d = pa[i].compareTo(pb[i]);
    if (d != 0) return d;
  }
  return 0;
}

bool adsmVersionMeets(String? have, String required) =>
    compareAdsmVersions(have, required) >= 0;

/// The host is running a *newer* ADSM than this app build knows about.
///
/// There is no version ceiling on purpose — the wire stays backward
/// compatible, so blocking would strand a phone that just has not updated yet.
/// But it is the one case "ADSM ready" hides a real mismatch, so it is logged
/// and surfaced instead of being silent.
bool adsmVersionAhead(String? have, [String required = kRequiredAdsmVersion]) =>
    have != null &&
    have.isNotEmpty &&
    compareAdsmVersions(have, required) > 0;

/// Whether [version] is ADSM ≥ 0.4.2 (supports `rpc.chunk` wire framing).
bool adsmSupportsWireChunks(String? version) =>
    adsmVersionMeets(version, '0.4.2');
