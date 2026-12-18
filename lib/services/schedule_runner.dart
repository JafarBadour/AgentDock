import '../data/local/app_database.dart';
import '../data/models/scheduled_job.dart';
import '../data/secure/safe_log.dart';
import 'agentdock_service.dart';
import 'schedule_sync_service.dart';

/// Left in [ScheduledJob.lastError] when the host has not accepted a job yet.
///
/// Execution is host-side, so a job that only exists on the phone never fires;
/// the row has to say so.
const kScheduleHostSyncPending = 'Saved on this device — not on the host yet.';

/// Outcome of [ScheduleRunner.saveJob].
class ScheduleSaveResult {
  const ScheduleSaveResult.synced() : error = null, syncedToHost = true;

  const ScheduleSaveResult.localOnly(this.error) : syncedToHost = false;

  final bool syncedToHost;

  /// Null when there simply was no host for the chat.
  final Object? error;
}

/// Thin phone-side schedule helper: sync/pull + host `run_now`.
///
/// Due execution runs on ADSM (`scheduler.py`), not on this timer.
class ScheduleRunner {
  ScheduleRunner({
    required AppDatabase db,
    required ScheduleSyncService sync,
    required AgentDockService dock,
    this.onJobsChanged,
  }) : _db = db,
       _sync = sync,
       _dock = dock;

  final AppDatabase _db;
  final ScheduleSyncService _sync;
  final AgentDockService _dock;
  final void Function()? onJobsChanged;

  bool _ticking = false;

  // Due execution is host-owned. Host pulls are explicit from Automations so a
  // periodic all-host sweep can never interrupt typing or scrolling.
  void dispose() {}

  /// Ask the host ADSM to run [jobId] immediately.
  Future<void> runNow(String jobId) async {
    try {
      await _sync.runNowOnHost(jobId);
    } catch (e) {
      SafeLog.d('schedule runNow failed', e);
      rethrow;
    } finally {
      onJobsChanged?.call();
    }
  }

  /// Pull host schedule state into local SQLite.
  ///
  /// When [syncCatalogFirst] is true, agent chats are imported before schedules
  /// so cross-device Automate lists can resolve foreign keys.
  Future<void> tick({bool syncCatalogFirst = false}) async {
    if (_ticking) return;
    _ticking = true;
    try {
      // Mac may have saved locally while host upsert failed — retry push first
      // so the phone can pull a complete set.
      await _sync.pushAllLocalJobs();
      await _sync.pullAllHosts(syncCatalogFirst: syncCatalogFirst);
      onJobsChanged?.call();
    } catch (e) {
      SafeLog.d('schedule sync tick failed', e);
    } finally {
      _ticking = false;
    }
  }

  /// Local + host upsert used by Automate UI and `/schedule`.
  ///
  /// The result says whether the host actually has the job. This used to be
  /// swallowed, so the editor reported a plain success for a schedule that
  /// existed only on the phone and would never fire.
  Future<ScheduleSaveResult> saveJob(ScheduledJob job) async {
    await _db.upsertScheduledJob(job);
    // Agent record must land on the host before (or with) the schedule, or
    // other devices cannot import the job (SQLite FK needs the chat row).
    try {
      await _dock.pushChatById(job.chatId);
    } catch (e) {
      SafeLog.d('schedule save: push agent ${job.chatId} failed', e);
    }
    try {
      final hostJob = await _sync.upsertToHost(job);
      if (hostJob == null) {
        // No host for this chat — nothing is going to run it.
        await _markPending(job);
        return const ScheduleSaveResult.localOnly(null);
      }
      await _db.upsertScheduledJob(hostJob);
      onJobsChanged?.call();
      return const ScheduleSaveResult.synced();
    } catch (e) {
      SafeLog.event(
        'schedule.host.upsert.failed',
        fields: {'job': job.id, 'chat': job.chatId},
        error: e,
      );
      // Keep local copy; host will get it on next successful sync attempt.
      await _markPending(job);
      return ScheduleSaveResult.localOnly(e);
    }
  }

  Future<void> _markPending(ScheduledJob job) async {
    await _db.upsertScheduledJob(
      job.copyWith(lastError: kScheduleHostSyncPending),
    );
    onJobsChanged?.call();
  }

  Future<void> deleteJob(String jobId) async {
    final existing = await _db.getScheduledJob(jobId);
    if (existing != null) {
      await _sync.deleteOnHost(existing);
    }
    await _db.deleteScheduledJob(jobId);
    onJobsChanged?.call();
  }
}
