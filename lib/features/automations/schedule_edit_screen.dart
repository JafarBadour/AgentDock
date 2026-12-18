import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../app/providers.dart';
import '../../data/models/agent_provider.dart';
import '../../data/models/chat.dart';
import '../../data/models/host.dart';
import '../../data/models/repo.dart';
import '../../data/models/scheduled_job.dart';
import '../../data/secure/safe_log.dart';
import '../../services/agent_runtime_host.dart';
import '../../services/schedule_runner.dart';
import '../agents/agents_screen.dart';
import 'device_time_zone.dart';

class ScheduleEditScreen extends ConsumerStatefulWidget {
  const ScheduleEditScreen({
    super.key,
    this.jobId,
    this.initialChatId,
    this.initialPrompt,
    this.initialContextSummary,
    this.useCompressedContext = false,
  });

  final String? jobId;
  final String? initialChatId;
  final String? initialPrompt;
  final String? initialContextSummary;
  final bool useCompressedContext;

  @override
  ConsumerState<ScheduleEditScreen> createState() => _ScheduleEditScreenState();
}

class _ScheduleEditScreenState extends ConsumerState<ScheduleEditScreen> {
  final _title = TextEditingController();
  final _prompt = TextEditingController();
  final _interval = TextEditingController(text: '60');
  final _donePrompt = TextEditingController();

  ScheduleKind _kind = ScheduleKind.daily;
  bool _enabled = true;
  bool _loading = true;
  bool _saving = false;
  bool _running = false;
  bool _attachContext = false;
  bool _repeatUntilDone = false;
  String? _contextSummary;
  /// Null = create a fresh agent chat when the schedule is saved.
  String? _chatId;
  int _hour = 9;
  int _minute = 0;

  /// IANA zone the hour/minute above belong to, shown next to the time.
  String? _timeZone;
  DateTime _onceAt = DateTime.now().add(const Duration(hours: 1));
  final Set<int> _weekdays = {DateTime.monday};
  ScheduledJob? _existing;

  List<_AgentOption> _agents = const [];
  List<_RepoOption> _repos = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _title.dispose();
    _prompt.dispose();
    _interval.dispose();
    _donePrompt.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final db = ref.read(appDatabaseProvider);
    // Default to this device's zone; a job that came from the host keeps the
    // zone the host recorded (set below).
    _timeZone = await DeviceTimeZone.resolve();
    final tree = await ref.read(agentsTreeProvider.future);
    final hostsById = {for (final h in tree.hosts) h.id: h};
    final options = <_AgentOption>[];
    final repos = <_RepoOption>[];
    for (final repo in tree.repos) {
      final host = hostsById[repo.hostId];
      if (host != null) {
        repos.add(_RepoOption(repo: repo, host: host));
      }
      for (final chat in tree.chatsByRepo[repo.id] ?? const <Chat>[]) {
        options.add(
          _AgentOption(
            chat: chat,
            repo: repo,
            host: host,
          ),
        );
      }
    }
    options.sort(
      (a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()),
    );
    repos.sort(
      (a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()),
    );

    if (widget.jobId != null) {
      final job = await db.getScheduledJob(widget.jobId!);
      if (job != null) {
        _existing = job;
        _title.text = job.title;
        _prompt.text = job.prompt;
        _kind = job.kind;
        _enabled = job.enabled;
        _chatId = job.chatId.isEmpty ? null : job.chatId;
        _hour = job.hour ?? 9;
        _minute = job.minute ?? 0;
        _interval.text = '${job.intervalMinutes ?? 60}';
        _onceAt = job.nextRunAt.toLocal();
        _weekdays
          ..clear()
          ..addAll(job.weekdays.isEmpty ? {DateTime.monday} : job.weekdays);
        _donePrompt.text = job.donePrompt ?? '';
        _timeZone = job.timeZone ?? _timeZone;
        _contextSummary = job.contextSummary;
        _attachContext =
            job.contextSummary != null && job.contextSummary!.isNotEmpty;
        _repeatUntilDone = job.repeatUntilDone;
      }
    } else {
      // New schedule: leave chat null unless caller passed one (e.g. from a chat).
      _chatId = widget.initialChatId;
      if (widget.initialPrompt != null && widget.initialPrompt!.isNotEmpty) {
        _prompt.text = widget.initialPrompt!;
      }
      if (widget.initialContextSummary != null &&
          widget.initialContextSummary!.isNotEmpty) {
        _contextSummary = widget.initialContextSummary;
        _attachContext = true;
      } else if (widget.useCompressedContext && _chatId != null) {
        final prefs = await SharedPreferences.getInstance();
        final ctx = prefs.getString('compressed_ctx_$_chatId');
        if (ctx != null && ctx.isNotEmpty) {
          _contextSummary = ctx;
          _attachContext = true;
        }
      }
    }

    if (mounted) {
      setState(() {
        _agents = options;
        _repos = repos;
        _loading = false;
      });
    }
  }

  Future<_RepoOption?> _pickRepoForNewAgent() async {
    if (_repos.isEmpty) return null;
    if (_repos.length == 1) return _repos.first;
    return showDialog<_RepoOption>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('Project for new agent'),
        children: [
          for (final r in _repos)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, r),
              child: Text(r.label),
            ),
        ],
      ),
    );
  }

  /// Creates a chat when Agent chat is left empty, then returns its id.
  Future<String?> _createAgentForSchedule({required String titleHint}) async {
    final picked = await _pickRepoForNewAgent();
    if (picked == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Add a host project first, or pick an agent chat.'),
          ),
        );
      }
      return null;
    }

    final title = titleHint.trim().isEmpty ? 'Scheduled agent' : titleHint.trim();
    final chatId = const Uuid().v4();
    final now = DateTime.now();
    final chat = Chat(
      id: chatId,
      repoId: picked.repo.id,
      title: title.length > 60 ? '${title.substring(0, 59)}…' : title,
      provider: AgentProvider.cursor,
      tmuxSession: AgentRuntimeHost.sessionNameForChat(chatId),
      status: ChatStatus.idle,
      sortOrder:
          await ref.read(appDatabaseProvider).nextChatSortOrder(picked.repo.id),
      titleUpdatedAt: now,
      createdAt: now,
      updatedAt: now,
    );
    await ref.read(appDatabaseProvider).upsertChat(chat);
    unawaited(() async {
      try {
        await ref.read(agentDockServiceProvider).pushAgent(
              host: picked.host,
              chat: chat,
              repo: picked.repo,
            );
      } catch (e) {
        SafeLog.d('schedule new-agent push failed', e);
      }
    }());
    ref.invalidate(agentsTreeProvider);
    return chatId;
  }

  Future<void> _pickOnceDate() async {
    final date = await showDatePicker(
      context: context,
      initialDate: _onceAt,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365 * 2)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_onceAt),
    );
    if (time == null || !mounted) return;
    setState(() {
      _onceAt = DateTime(
        date.year,
        date.month,
        date.day,
        time.hour,
        time.minute,
      );
    });
  }

  Future<void> _pickDailyTime() async {
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _hour, minute: _minute),
    );
    if (time == null || !mounted) return;
    setState(() {
      _hour = time.hour;
      _minute = time.minute;
    });
  }

  Future<void> _save() async {
    final prompt = _prompt.text.trim();
    if (prompt.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Prompt is required.')),
      );
      return;
    }
    if (_kind == ScheduleKind.weekly && _weekdays.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Pick at least one weekday.')),
      );
      return;
    }

    setState(() => _saving = true);
    final now = DateTime.now();
    final intervalMins = int.tryParse(_interval.text.trim()) ?? 60;
    final title = _title.text.trim().isEmpty
        ? (prompt.length > 40 ? '${prompt.substring(0, 40)}…' : prompt)
        : _title.text.trim();

    var chatId = _chatId;
    if (chatId == null || chatId.isEmpty) {
      final created = await _createAgentForSchedule(titleHint: title);
      if (created == null) {
        if (mounted) setState(() => _saving = false);
        return;
      }
      chatId = created;
      _chatId = created;
    }

    final next = _kind == ScheduleKind.once
        ? _onceAt
        : ScheduledJob.initialNextRun(
            kind: _kind,
            now: now,
            preferred: _kind == ScheduleKind.once ? _onceAt : null,
            intervalMinutes: intervalMins,
            hour: _hour,
            minute: _minute,
            weekdays: _weekdays.toList()..sort(),
          );

    final done = _donePrompt.text.trim();
    final job = ScheduledJob(
      timeZone: _timeZone,
      id: _existing?.id ?? const Uuid().v4(),
      number: _existing?.number ??
          await ref.read(appDatabaseProvider).nextScheduledJobNumber(),
      title: title,
      chatId: chatId,
      prompt: prompt,
      kind: _kind,
      enabled: _enabled,
      intervalMinutes: _kind == ScheduleKind.interval ? intervalMins : null,
      hour: (_kind == ScheduleKind.daily || _kind == ScheduleKind.weekly)
          ? _hour
          : null,
      minute: (_kind == ScheduleKind.daily || _kind == ScheduleKind.weekly)
          ? _minute
          : null,
      weekdays:
          _kind == ScheduleKind.weekly ? (_weekdays.toList()..sort()) : const [],
      nextRunAt: next,
      lastRunAt: _existing?.lastRunAt,
      lastError: null,
      donePrompt: done.isEmpty ? null : done,
      contextSummary: _attachContext ? _contextSummary : null,
      repeatUntilDone: done.isNotEmpty && _repeatUntilDone,
      createdAt: _existing?.createdAt ?? now,
      updatedAt: now,
    );

    // saveJob used to swallow the host failure, so this screen reported
    // success for a schedule that only existed on the phone — and schedules
    // only ever run on the host.
    ScheduleSaveResult result;
    try {
      result = await ref.read(scheduleRunnerProvider).saveJob(job);
    } catch (e) {
      result = ScheduleSaveResult.localOnly(e);
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (!result.syncedToHost) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.error == null
                ? 'Saved on this device — no host for that agent yet, so it '
                    'will not run until one connects.'
                : 'Saved on this device — the host did not take it: '
                    '${result.error}',
          ),
          duration: const Duration(seconds: 8),
        ),
      );
    }
    context.pop();
  }

  Future<void> _delete() async {
    final id = _existing?.id;
    if (id == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete schedule?'),
        content: const Text('This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await ref.read(scheduleRunnerProvider).deleteJob(id);
    if (mounted) context.pop();
  }

  Future<void> _runNow() async {
    if (_existing == null) {
      await _save();
      return;
    }
    setState(() => _running = true);
    try {
      await ref.read(scheduleRunnerProvider).runNow(_existing!.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Host is running the schedule.')),
        );
      }
      await _load();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Run failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final ctxPreview = _contextSummary?.trim() ?? '';
    final hasCtx = ctxPreview.isNotEmpty;
    final selectedChatId =
        _agents.any((a) => a.chat.id == _chatId) ? _chatId : null;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _existing == null
              ? 'New schedule'
              : 'Edit ${_existing!.numberLabel}',
        ),
        actions: [
          if (_existing != null)
            IconButton(
              tooltip: 'Delete',
              onPressed: _delete,
              icon: const Icon(Icons.delete_outline),
            ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: [
          TextField(
            controller: _title,
            decoration: const InputDecoration(
              labelText: 'Title',
              hintText: 'Optional — defaults from prompt',
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String?>(
            // ignore: deprecated_member_use
            value: selectedChatId,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Agent chat',
              helperText: 'Leave empty to create a new agent on save',
            ),
            items: [
              const DropdownMenuItem<String?>(
                value: null,
                child: Text('New agent (on save)'),
              ),
              for (final a in _agents)
                DropdownMenuItem<String?>(
                  value: a.chat.id,
                  child: Text(
                    a.label,
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
                ),
            ],
            onChanged: (v) => setState(() => _chatId = v),
          ),
          if (_repos.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'No projects yet — create an agent and pick a folder first.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          const SizedBox(height: 16),
          TextField(
            controller: _prompt,
            minLines: 4,
            maxLines: 10,
            decoration: const InputDecoration(
              labelText: 'Prompt',
              alignLabelWithHint: true,
              hintText: 'What should the agent do when this fires?',
            ),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _donePrompt,
            minLines: 2,
            maxLines: 5,
            decoration: const InputDecoration(
              labelText: 'Done criteria (optional)',
              alignLabelWithHint: true,
              hintText:
                  'After each run we ask if this is finished. '
                  'The agent must answer with first word yes or no, then explain.',
              helperText: 'yes = stop automation · no = keep running',
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Repeat until done'),
            subtitle: const Text(
              'Keep the schedule enabled until the agent answers yes',
            ),
            value: _repeatUntilDone,
            onChanged: (v) => setState(() => _repeatUntilDone = v),
          ),
          if (hasCtx)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Attach compressed context'),
              subtitle: Text(
                ctxPreview.length > 120
                    ? '${ctxPreview.substring(0, 120)}…'
                    : ctxPreview,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              value: _attachContext,
              onChanged: (v) => setState(() => _attachContext = v),
            ),
          const SizedBox(height: 12),
          Text('Schedule', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final k in ScheduleKind.values)
                ChoiceChip(
                  label: Text(k.label),
                  selected: _kind == k,
                  onSelected: (_) => setState(() => _kind = k),
                ),
            ],
          ),
          const SizedBox(height: 16),
          ..._kindFields(context),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Enabled'),
            subtitle: const Text(
              'Runs on the host ADSM even if this phone is offline',
            ),
            value: _enabled,
            onChanged: (v) => setState(() => _enabled = v),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? 'Saving…' : 'Save'),
          ),
          if (_existing != null) ...[
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _running || _saving ? null : _runNow,
              child: Text(_running ? 'Running…' : 'Run now'),
            ),
          ],
        ],
      ),
    );
  }

  String get _timeOfDayLabel {
    final clock = '${_hour.toString().padLeft(2, '0')}:'
        '${_minute.toString().padLeft(2, '0')}';
    final zone = _timeZone;
    return zone == null || zone.isEmpty ? clock : '$clock $zone';
  }

  List<Widget> _kindFields(BuildContext context) {
    switch (_kind) {
      case ScheduleKind.once:
        return [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Run at'),
            subtitle: Text(_fmt(_onceAt)),
            trailing: const Icon(Icons.event),
            onTap: _pickOnceDate,
          ),
        ];
      case ScheduleKind.interval:
        return [
          TextField(
            controller: _interval,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Every N minutes',
              helperText: 'Minimum 1 · first run after save',
            ),
          ),
        ];
      case ScheduleKind.daily:
        return [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Time of day'),
            // Name the zone: the host decides when "09:00" is, and it is not
            // always in the same country as the phone.
            subtitle: Text(_timeOfDayLabel),
            trailing: const Icon(Icons.schedule),
            onTap: _pickDailyTime,
          ),
        ];
      case ScheduleKind.weekly:
        return [
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Time of day'),
            // Name the zone: the host decides when "09:00" is, and it is not
            // always in the same country as the phone.
            subtitle: Text(_timeOfDayLabel),
            trailing: const Icon(Icons.schedule),
            onTap: _pickDailyTime,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              for (final day in const [
                DateTime.monday,
                DateTime.tuesday,
                DateTime.wednesday,
                DateTime.thursday,
                DateTime.friday,
                DateTime.saturday,
                DateTime.sunday,
              ])
                FilterChip(
                  label: Text(_dayName(day)),
                  selected: _weekdays.contains(day),
                  onSelected: (on) {
                    setState(() {
                      if (on) {
                        _weekdays.add(day);
                      } else {
                        _weekdays.remove(day);
                      }
                    });
                  },
                ),
            ],
          ),
        ];
    }
  }

  static String _dayName(int d) => switch (d) {
        1 => 'Mon',
        2 => 'Tue',
        3 => 'Wed',
        4 => 'Thu',
        5 => 'Fri',
        6 => 'Sat',
        7 => 'Sun',
        _ => '?',
      };

  static String _fmt(DateTime dt) {
    final l = dt.toLocal();
    String p(int n) => n.toString().padLeft(2, '0');
    return '${l.year}-${p(l.month)}-${p(l.day)} ${p(l.hour)}:${p(l.minute)}';
  }
}

class _AgentOption {
  const _AgentOption({
    required this.chat,
    required this.repo,
    this.host,
  });

  final Chat chat;
  final Repo repo;
  final Host? host;

  String get label {
    final hostLabel = host?.displayLabel ?? 'host';
    return '${chat.title} · ${repo.name} · $hostLabel';
  }
}

class _RepoOption {
  const _RepoOption({required this.repo, required this.host});

  final Repo repo;
  final Host host;

  String get label => '${repo.name} · ${host.displayLabel}';
}
