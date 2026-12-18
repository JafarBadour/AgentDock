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
    'caeaf06413c93f1eb3c6e46f9401030dff3b9436e950b41a30221053742feb7f';

/// [kAdsmPayloadDigest] trimmed to what a status row can show.
const String kAdsmPayloadDigestShort = 'caeaf06413c9';
