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
    'acc361d1475b9dfa37ff1253a87f1adcf8ce952d10cf39a738a9d0bfb7907692';

/// [kAdsmPayloadDigest] trimmed to what a status row can show.
const String kAdsmPayloadDigestShort = 'acc361d1475b';
