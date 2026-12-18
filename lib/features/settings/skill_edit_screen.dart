import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../app/platform_layout.dart';
import '../../app/providers.dart';
import '../../data/models/host.dart';
import '../../data/models/skill.dart';
import '../../data/secure/safe_log.dart';
import '../../services/skill_folder_importer.dart';
import 'embedded_panel_header.dart';
import 'settings_screen.dart';

class SkillEditScreen extends ConsumerStatefulWidget {
  const SkillEditScreen({super.key, this.skillId, this.embedded = false});

  final String? skillId;
  final bool embedded;

  @override
  ConsumerState<SkillEditScreen> createState() => _SkillEditScreenState();
}

/// Lowercases and turns each space / underscore into one hyphen, in place.
///
/// Length-preserving on purpose: anything that shortens the text while the
/// user is typing moves the caret out from under them.
class _SkillNameFormatter extends TextInputFormatter {
  const _SkillNameFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final text =
        newValue.text.toLowerCase().replaceAll(RegExp(r'[\s_]'), '-');
    if (text == newValue.text) return newValue;
    return TextEditingValue(
      text: text,
      selection: newValue.selection,
      composing: TextRange.empty,
    );
  }
}

class _SkillEditScreenState extends ConsumerState<SkillEditScreen> {
  final _name = TextEditingController();
  final _nameFocus = FocusNode();
  final _description = TextEditingController();
  final _body = TextEditingController();
  bool _disableModelInvocation = false;
  bool _loading = true;
  bool _saving = false;
  AgentSkill? _existing;
  List<Host> _hosts = const [];
  final Map<String, SkillHostLink> _links = {};
  final Set<String> _busyHosts = {};
  List<SkillBundleFile> _bundleFiles = const [];
  String? _bundleSourceLabel;

  @override
  void initState() {
    super.initState();
    _nameFocus.addListener(() {
      if (!_nameFocus.hasFocus) _slugifyName();
    });
    unawaited(_load());
  }

  /// Tidy `code--review` / a trailing hyphen into a legal folder name once the
  /// user is done with the field, never mid-word.
  void _slugifyName() {
    final raw = _name.text.trim();
    if (raw.isEmpty || AgentSkill.isValidName(raw)) return;
    final slug = AgentSkill.slugify(raw);
    if (slug == raw) return;
    _name.value = TextEditingValue(
      text: slug,
      selection: TextSelection.collapsed(offset: slug.length),
    );
  }

  Future<void> _load() async {
    final db = ref.read(appDatabaseProvider);
    final hosts = await db.listHosts();
    AgentSkill? skill;
    if (widget.skillId != null) {
      skill = await db.getSkill(widget.skillId!);
      if (skill != null) {
        _name.text = skill.name;
        _description.text = skill.description;
        _body.text = skill.bodyMarkdown;
        _disableModelInvocation = skill.disableModelInvocation;
        _bundleFiles = skill.bundleFiles;
        final links = await db.listSkillHostLinks(skillId: skill.id);
        for (final link in links) {
          _links[link.hostId] = link;
        }
      }
    }
    if (!mounted) return;
    setState(() {
      _existing = skill;
      _hosts = hosts;
      _loading = false;
    });
  }

  Future<AgentSkill?> _saveDefinition() async {
    var name = _name.text.trim().toLowerCase();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Name is required.')),
      );
      return null;
    }
    if (!AgentSkill.isValidName(name)) {
      name = AgentSkill.slugify(name);
      _name.text = name;
    }
    if (!AgentSkill.isValidName(name)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Name must be lowercase letters, numbers, and hyphens '
            '(e.g. code-review).',
          ),
        ),
      );
      return null;
    }
    final description = _description.text.trim();
    if (description.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Description is required — the agent uses it to decide when '
            'to apply the skill.',
          ),
        ),
      );
      return null;
    }
    final body = _body.text.trim();
    if (body.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Skill body (markdown) is required.')),
      );
      return null;
    }

    final existingByName = _existing == null
        ? await ref.read(appDatabaseProvider).findSkillByName(name)
        : null;
    if (_existing == null && existingByName != null) {
      if (!mounted) return null;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'A skill named "$name" already exists — open it instead of '
            'creating a duplicate.',
          ),
        ),
      );
      return null;
    }

    final skill = AgentSkill(
      id: _existing?.id ?? const Uuid().v4(),
      name: name,
      description: description,
      bodyMarkdown: body,
      disableModelInvocation: _disableModelInvocation,
      createdAt: _existing?.createdAt ?? DateTime.now(),
      bundleFiles: _bundleFiles,
    );
    await ref.read(appDatabaseProvider).upsertSkill(skill);
    ref.invalidate(skillListProvider);
    ref.invalidate(skillHostLinksProvider);
    setState(() => _existing = skill);
    return skill;
  }

  Future<void> _importFolder() async {
    final path = await FilePicker.getDirectoryPath(
      dialogTitle: 'Select skill folder (contains SKILL.md)',
    );
    if (path == null) return;
    try {
      final imported = await SkillFolderImporter.load(path);
      if (!mounted) return;
      setState(() {
        if (_existing == null || _name.text.trim().isEmpty) {
          _name.text = imported.name;
        }
        _description.text = imported.description;
        _body.text = imported.bodyMarkdown;
        _disableModelInvocation = imported.disableModelInvocation;
        _bundleFiles = imported.bundleFiles;
        _bundleSourceLabel = p.basename(imported.sourcePath);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Loaded ${imported.name}'
            '${imported.fileCount == 0 ? '' : ' + ${imported.fileCount} file(s)'}. '
            'Save to keep, then enable hosts to deploy.',
          ),
        ),
      );
    } catch (e) {
      SafeLog.d('Skill folder import failed', e);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Import failed: $e')),
      );
    }
  }

  Future<void> _saveOnly() async {
    setState(() => _saving = true);
    try {
      final skill = await _saveDefinition();
      if (skill != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Skill saved.')),
        );
        if (widget.skillId == null) {
          if (widget.embedded) {
            openSettingsSubpage(context, ref, '/settings/skills/${skill.id}');
          } else {
            context.replace('/settings/skills/${skill.id}');
          }
        }
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _toggleHost(Host host, bool enable) async {
    final skill = await _saveDefinition();
    if (skill == null || !mounted) return;

    setState(() => _busyHosts.add(host.id));
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          enable
              ? 'Installing ${skill.name} on ${host.displayLabel}…'
              : 'Removing ${skill.name} from ${host.displayLabel}…',
        ),
        duration: const Duration(seconds: 2),
      ),
    );

    try {
      final deploy = ref.read(skillDeployServiceProvider);
      final link = enable
          ? await deploy.deployToHost(skill: skill, host: host)
          : await deploy.removeFromHost(skill: skill, host: host);
      if (!mounted) return;
      setState(() {
        _links[host.id] = link;
        _busyHosts.remove(host.id);
      });
      ref.invalidate(skillListProvider);
      ref.invalidate(skillHostLinksProvider);
      final ok = link.installStatus == SkillHostInstallStatus.installed ||
          link.installStatus == SkillHostInstallStatus.removed;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? (enable
                    ? 'Done — ${skill.name} installed on ${host.displayLabel}'
                    : 'Done — ${skill.name} removed from ${host.displayLabel}')
                : 'Failed on ${host.displayLabel}: ${link.installDetail ?? link.installStatus.name}',
          ),
          duration: const Duration(seconds: 5),
        ),
      );
    } catch (e) {
      SafeLog.d('Skill host toggle failed', e);
      if (!mounted) return;
      setState(() => _busyHosts.remove(host.id));
      messenger.showSnackBar(SnackBar(content: Text('Failed: $e')));
    }
  }

  /// Hosts this skill is believed to be installed on right now.
  List<Host> get _installedHosts => [
        for (final host in _hosts)
          if (_links[host.id]?.enabled == true &&
              _links[host.id]?.installStatus ==
                  SkillHostInstallStatus.installed)
            host,
      ];

  Future<void> _delete() async {
    final skill = _existing;
    if (skill == null) return;
    final installed = _installedHosts;

    // Deleting the local definition used to leave ~/.cursor/skills/<name>/ and
    // ~/.claude/skills/<name>/ on every host with no UI left to remove them.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${skill.name}?'),
        content: Text(
          installed.isEmpty
              ? 'No host currently has it, so this only removes the local '
                  'definition.'
              : 'The skill folder will also be removed from '
                  '${installed.map((h) => h.displayLabel).join(', ')} over SSH.',
        ),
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
    if (confirmed != true || !mounted) return;

    setState(() => _saving = true);
    final failures = <String>[];
    final deploy = ref.read(skillDeployServiceProvider);
    for (final host in installed) {
      try {
        final link = await deploy.removeFromHost(skill: skill, host: host);
        if (link.installStatus != SkillHostInstallStatus.removed) {
          failures.add(
            '${host.displayLabel}: ${link.installDetail ?? link.installStatus.name}',
          );
        }
      } catch (e) {
        SafeLog.event(
          'skill.delete.remove.failed',
          fields: {'skill': skill.name, 'host': host.id},
          error: e,
        );
        failures.add('${host.displayLabel}: $e');
      }
    }

    await ref.read(appDatabaseProvider).deleteSkill(skill.id);
    ref.invalidate(skillListProvider);
    ref.invalidate(skillHostLinksProvider);
    if (!mounted) return;
    setState(() => _saving = false);
    if (failures.isNotEmpty) {
      // Say which hosts still have it, so the user can clean up by hand.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Deleted locally; still installed on ${failures.join(' · ')}',
          ),
          duration: const Duration(seconds: 8),
        ),
      );
    }
    if (widget.embedded) {
      closeSettingsSubpage(context, ref);
    } else {
      context.pop();
    }
  }

  @override
  void dispose() {
    _nameFocus.dispose();
    _name.dispose();
    _description.dispose();
    _body.dispose();
    super.dispose();
  }

  void _backToSettings() {
    if (widget.embedded) {
      closeSettingsSubpage(context, ref);
      return;
    }
    if (context.canPop()) {
      context.pop();
    } else {
      context.go('/settings');
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep host toggles in sync when Agents refresh probes remotes.
    ref.listen(skillHostLinksProvider, (prev, next) {
      next.whenData((links) {
        if (_existing == null) return;
        final mine = {
          for (final l in links)
            if (l.skillId == _existing!.id) l.hostId: l,
        };
        if (!mounted) return;
        setState(() {
          _links
            ..clear()
            ..addAll(mine);
        });
      });
    });

    if (_loading) {
      if (widget.embedded) {
        return const Center(child: CircularProgressIndicator());
      }
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final title = _existing == null ? 'Add skill' : _existing!.name;
    final form = ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _name,
          focusNode: _nameFocus,
          // One character per character: typing `code review` used to drop the
          // space, then glue the words into `codereview`.
          inputFormatters: const [_SkillNameFormatter()],
          decoration: const InputDecoration(
            labelText: 'Name',
            hintText: 'code-review',
            helperText: 'Lowercase letters, numbers, hyphens — becomes the folder name',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _slugifyName(),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _description,
          minLines: 2,
          maxLines: 4,
          decoration: const InputDecoration(
            labelText: 'Description',
            hintText:
                'Reviews PRs against team standards. Use when the user asks for a code review or mentions a pull request.',
            helperText: 'Third person — the agent uses this to decide when to apply the skill',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _body,
          minLines: 12,
          maxLines: 24,
          decoration: const InputDecoration(
            labelText: 'SKILL.md body',
            alignLabelWithHint: true,
            hintText:
                '# Code review\n\n## Instructions\n1. …\n\n## Examples\n…',
            border: OutlineInputBorder(),
          ),
          style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: _saving ? null : () => unawaited(_importFolder()),
              icon: const Icon(Icons.folder_open, size: 18),
              label: const Text('Import folder'),
            ),
            if (_bundleFiles.isNotEmpty) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: () => setState(() {
                  _bundleFiles = const [];
                  _bundleSourceLabel = null;
                }),
                child: const Text('Clear files'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _bundleFiles.isEmpty
              ? 'Optional: import a skill folder to include scripts/, '
                  'references/, assets/, and other files alongside SKILL.md.'
              : 'Supporting files'
                  '${_bundleSourceLabel == null ? '' : ' (from $_bundleSourceLabel)'}'
                  ': ${_bundleFiles.length}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        if (_bundleFiles.isNotEmpty) ...[
          const SizedBox(height: 8),
          ..._bundleFiles.take(40).map(
                (f) => Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    '• ${f.relativePath} (${_formatBytes(f.sizeBytes)})',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                        ),
                  ),
                ),
              ),
          if (_bundleFiles.length > 40)
            Text(
              '…and ${_bundleFiles.length - 40} more',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
        const SizedBox(height: 8),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Slash-command only'),
          subtitle: const Text(
            'When on, the skill loads only via /name — not from ambient context',
          ),
          value: _disableModelInvocation,
          onChanged: (v) => setState(() => _disableModelInvocation = v),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _saving ? null : _saveOnly,
          child: Text(_saving ? 'Saving…' : 'Save skill'),
        ),
        const SizedBox(height: 28),
        Text(
          'Install on hosts',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        Text(
          'Toggle a host to write the full skill folder under '
          '~/.cursor/skills/<name>/ and ~/.claude/skills/<name>/ over SSH.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        if (_hosts.isEmpty)
          const Text('Add a host first in the Hosts tab.')
        else
          ..._hosts.map((host) {
            final link = _links[host.id];
            final enabled = link?.installStatus ==
                    SkillHostInstallStatus.installed &&
                link?.enabled == true;
            final busy = _busyHosts.contains(host.id) ||
                link?.installStatus == SkillHostInstallStatus.installing;
            final statusLabel = link == null
                ? 'not synced'
                : link.installStatus == SkillHostInstallStatus.installed
                    ? (link.targetsLabel.isNotEmpty
                        ? link.targetsLabel
                        : 'installed')
                    : link.installStatus.name;
            return SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(host.displayLabel),
              subtitle: Text(
                [
                  host.endpointLabel,
                  statusLabel,
                  if (link?.installDetail != null &&
                      link!.installDetail!.isNotEmpty &&
                      link.installStatus != SkillHostInstallStatus.installed)
                    link.installDetail!,
                ].join(' · '),
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
              ),
              value: enabled || busy && link?.enabled == true,
              onChanged: busy ? null : (v) => unawaited(_toggleHost(host, v)),
              secondary: busy
                  ? const SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      link?.installStatus == SkillHostInstallStatus.installed
                          ? Icons.check_circle_outline
                          : Icons.auto_awesome_outlined,
                    ),
            );
          }),
        if (_existing != null) ...[
          const SizedBox(height: 24),
          OutlinedButton.icon(
            onPressed: _saving ? null : _delete,
            icon: const Icon(Icons.delete_outline),
            label: const Text('Delete skill'),
          ),
        ],
      ],
    );

    if (widget.embedded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          EmbeddedPanelHeader(
            title: title,
            onBack: _backToSettings,
            showDivider: false,
          ),
          Expanded(child: form),
        ],
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: _backToSettings,
        ),
      ),
      body: form,
    );
  }
}

String _formatBytes(int n) {
  if (n < 1024) return '${n}B';
  if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)}KB';
  return '${(n / (1024 * 1024)).toStringAsFixed(1)}MB';
}
