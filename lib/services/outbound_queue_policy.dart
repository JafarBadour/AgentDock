import '../data/models/chat_message.dart';

/// How long a queued prompt stays worth sending.
///
/// The queue exists for a send that failed seconds ago, though the chat may
/// not be reopened until the next day. Past this it is history: the host has
/// almost certainly run the turn (and refuses the repeat), and offering it
/// again reads as the agent starting work on an old message unasked.
const Duration kOutboundQueueMaxAge = Duration(hours: 24);

/// The queue entries still worth delivering.
///
/// Drops anything the host has confirmed ([delivered]) and anything older than
/// [maxAge]. Order is preserved.
List<ChatMessage> pruneStaleOutbound(
  List<ChatMessage> queue, {
  required Set<String> delivered,
  DateTime? now,
  Duration maxAge = kOutboundQueueMaxAge,
}) {
  if (queue.isEmpty) return queue;
  final at = now ?? DateTime.now();
  return [
    for (final m in queue)
      if (!delivered.contains(m.id) && at.difference(m.createdAt) <= maxAge) m,
  ];
}

/// Fold another device's queue (as carried by the host's chat record) into
/// this device's.
///
/// The local queue is never shortened here: the record is a snapshot of what
/// *some* device still had to send, not an authority on what this one does.
/// Overwriting from it is how a message the host refused months ago kept
/// coming back — each device re-imported the other's stale copy, re-sent it,
/// and pushed it straight back into the record.
///
/// Only entries this device has not queued, the host has not confirmed, and
/// that are younger than [maxAge] are appended.
List<ChatMessage> mergeImportedOutbound({
  required List<ChatMessage> local,
  required List<ChatMessage> imported,
  required Set<String> delivered,
  DateTime? now,
  Duration maxAge = kOutboundQueueMaxAge,
}) {
  if (imported.isEmpty) return local;
  final have = {for (final m in local) m.id};
  final fresh = pruneStaleOutbound(
    [
      for (final m in imported)
        if (!have.contains(m.id)) m,
    ],
    delivered: delivered,
    now: now,
    maxAge: maxAge,
  );
  if (fresh.isEmpty) return local;
  return [...local, ...fresh];
}
