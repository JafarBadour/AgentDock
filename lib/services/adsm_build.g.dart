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
    '762aff0f73c819e8530ab3a3640e54b8d06ad7eb979c897a08f8fe23195f4992';

/// [kAdsmPayloadDigest] trimmed to what a status row can show.
const String kAdsmPayloadDigestShort = '762aff0f73c8';
