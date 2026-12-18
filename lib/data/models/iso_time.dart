/// One spelling for every timestamp that leaves the device.
///
/// SQLite stores these as TEXT and every ordering/watermark comparison in
/// [AppDatabase] is a *string* compare (`ORDER BY created_at`,
/// `updated_at < ?`, `m.created_at > c.last_read_at`). Mixing
/// `2026-12-18T10:00:00.000` (naive device-local, what `DateTime.now()`
/// serializes to) with `2026-12-18T09:00:00.000Z` (what the host writes) makes
/// those compares nonsense: for a CET user every host-written row sorts an hour
/// behind, the Agents list stops sorting by activity, and
/// [AppDatabase.touchChatActivity]'s forward-only guard refuses the write.
///
/// So: **write** with [isoUtc], **read** with [parseLocal]. Stored text is
/// always UTC with a `Z`, in-memory [DateTime]s are always device-local and
/// therefore comparable with `DateTime.now()`.
library;

/// UTC ISO-8601 (`…Z`) — the only form written to SQLite or a host catalog.
String isoUtc(DateTime at) => at.toUtc().toIso8601String();

/// [isoUtc], or null for a null clock.
String? isoUtcOrNull(DateTime? at) => at == null ? null : isoUtc(at);

/// Parse a stored timestamp back to device-local time.
///
/// Tolerates the naive rows written before the v25 migration: `DateTime.parse`
/// already reads those as local, and `.toLocal()` is then a no-op.
DateTime parseLocal(String raw) => DateTime.parse(raw).toLocal();

/// [parseLocal] for a nullable / possibly-garbage column.
DateTime? tryParseLocal(Object? raw) {
  if (raw is! String || raw.isEmpty) return null;
  return DateTime.tryParse(raw)?.toLocal();
}
