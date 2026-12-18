import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:uuid/uuid.dart';

import '../../app/providers.dart';
import '../../data/models/host.dart';
import '../../data/secure/safe_log.dart';
import '../agents/agents_screen.dart';
import 'hosts_screen.dart';

class HostEditScreen extends ConsumerStatefulWidget {
  const HostEditScreen({super.key, this.hostId});

  final String? hostId;

  @override
  ConsumerState<HostEditScreen> createState() => _HostEditScreenState();
}

/// What a host delete is about to take with it.
class _HostDeleteImpact {
  const _HostDeleteImpact({
    required this.repos,
    required this.chats,
    required this.messages,
  });

  final int repos;
  final int chats;
  final int messages;

  bool get isEmpty => repos == 0 && chats == 0 && messages == 0;

  String get sentence {
    final parts = <String>[
      if (repos > 0) '$repos project${repos == 1 ? '' : 's'}',
      if (chats > 0) '$chats agent chat${chats == 1 ? '' : 's'}',
      if (messages > 0) '$messages message${messages == 1 ? '' : 's'}',
    ];
    if (parts.isEmpty) return 'Nothing else is stored under it.';
    if (parts.length == 1) return 'This also deletes ${parts.first}.';
    final last = parts.removeLast();
    return 'This also deletes ${parts.join(', ')} and $last.';
  }
}

class _HostEditScreenState extends ConsumerState<HostEditScreen> {
  final _formKey = GlobalKey<FormState>();
  final _alias = TextEditingController();
  final _hostname = TextEditingController();
  final _username = TextEditingController();
  final _port = TextEditingController(text: '22');
  final _password = TextEditingController();
  String? _jumpHostId;

  /// Field values as loaded, so Back can tell edits from an untouched form.
  Map<String, String> _pristine = const {};
  bool _loading = true;
  bool _saving = false;
  bool _obscurePassword = true;
  bool _hasStoredPassword = false;
  /// True when the user typed into the password field this session.
  bool _passwordDirty = false;
  /// Stable id for a not-yet-saved host (so Test can store a password).
  String? _draftId;
  String? _testResult;
  Host? _existing;
  List<Host> _allHosts = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final db = ref.read(appDatabaseProvider);
    final store = ref.read(secureStoreProvider);
    _allHosts = await db.listHosts();
    if (widget.hostId != null) {
      final host = await db.getHost(widget.hostId!);
      if (host != null) {
        _existing = host;
        _alias.text = host.alias;
        _hostname.text = host.hostname;
        _username.text = host.username;
        _port.text = '${host.port}';
        _jumpHostId = host.jumpHostId;
        _hasStoredPassword = await store.hasHostPassword(host.id);
      }
    }
    _pristine = _snapshot();
    if (mounted) setState(() => _loading = false);
  }

  Map<String, String> _snapshot() => {
        'alias': _alias.text,
        'hostname': _hostname.text,
        'username': _username.text,
        'port': _port.text,
        'jump': _jumpHostId ?? '',
      };

  /// True when leaving now would throw away typing.
  bool get _dirty {
    if (_passwordDirty && _password.text.isNotEmpty) return true;
    final now = _snapshot();
    for (final entry in _pristine.entries) {
      if (now[entry.key] != entry.value) return true;
    }
    return false;
  }

  /// Back on a half-filled host form used to discard it without a word.
  Future<bool> _confirmDiscard() async {
    final discard = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Discard changes?'),
        content: Text(
          _existing == null
              ? 'This host has not been saved yet.'
              : 'Your edits to ${_existing!.displayLabel} are not saved.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep editing'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    return discard == true;
  }

  Host _draftHost({required String id}) {
    return Host(
      id: id,
      alias: _alias.text.trim().isEmpty
          ? _hostname.text.trim()
          : _alias.text.trim(),
      hostname: _hostname.text.trim(),
      username: _username.text.trim(),
      port: int.tryParse(_port.text.trim()) ?? 22,
      jumpHostId: _jumpHostId,
      sortOrder: _existing?.sortOrder ?? 0,
      createdAt: _existing?.createdAt ?? DateTime.now(),
    );
  }

  Future<void> _persistPassword(String hostId) async {
    final store = ref.read(secureStoreProvider);
    if (!_passwordDirty) return;
    final typed = _password.text;
    // Empty dirty field clears a previously stored password.
    await store.saveHostPassword(hostId, typed.isEmpty ? null : typed);
    _hasStoredPassword = typed.isNotEmpty;
    _passwordDirty = false;
  }

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    if (_jumpHostId != null && _jumpHostId == (_existing?.id)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('A host cannot use itself as ProxyJump.')),
      );
      return;
    }
    setState(() => _saving = true);
    final db = ref.read(appDatabaseProvider);
    final id = _existing?.id ?? _draftId ?? const Uuid().v4();
    _draftId = id;
    var host = _draftHost(id: id);
    if (_existing == null) {
      host = host.copyWith(sortOrder: await db.nextHostSortOrder());
    }
    await db.upsertHost(host);
    await _persistPassword(id);
    // The pool still holds a connection to the old endpoint / credentials;
    // without this the next command, and "Test", silently talk to the host the
    // user just edited away from.
    ref.read(sshServiceProvider).invalidate(id);
    ref.invalidate(hostsListProvider);
    ref.invalidate(agentsTreeProvider);
    _pristine = _snapshot();
    if (mounted) {
      setState(() => _saving = false);
      context.pop();
    }
  }

  Future<void> _test() async {
    setState(() {
      _saving = true;
      _testResult = 'Connecting…';
    });
    try {
      final id = _existing?.id ?? (_draftId ??= const Uuid().v4());
      // Persist password first so the test uses what the user typed.
      if (_passwordDirty) {
        await _persistPassword(id);
      }
      final host = _draftHost(id: id);
      // Test must dial what is on screen. Reusing the pooled connection made a
      // typo'd hostname or port report OK against the previous endpoint.
      ref.read(sshServiceProvider).invalidate(id);
      final result = await ref.read(sshServiceProvider).testConnection(host);
      setState(() {
        _testResult =
            result.ok ? 'OK: ${result.detail}' : 'Failed: ${result.error}';
      });
    } catch (e) {
      SafeLog.d('host test failed', e);
      setState(() => _testResult = 'Failed: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Everything the `ON DELETE CASCADE` chain would take with the host.
  Future<_HostDeleteImpact> _deleteImpact(String hostId) async {
    final db = ref.read(appDatabaseProvider);
    final repos = await db.listRepos(hostId: hostId);
    var chats = 0;
    var messages = 0;
    for (final repo in repos) {
      final rows = await db.listChats(repo.id);
      chats += rows.length;
      for (final chat in rows) {
        messages += await db.countMessages(chat.id);
      }
    }
    return _HostDeleteImpact(
      repos: repos.length,
      chats: chats,
      messages: messages,
    );
  }

  Future<void> _delete() async {
    if (_existing == null) return;
    final host = _existing!;
    final id = host.id;
    setState(() => _saving = true);
    final _HostDeleteImpact impact;
    try {
      impact = await _deleteImpact(id);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;

    // Deleting a host used to be one unconfirmed tap that cascaded through
    // repos → chats → messages. Say what disappears before it does.
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${host.displayLabel}?'),
        content: Text(
          '${impact.sentence}\n\n'
          'Agents on the host keep running; only this phone\'s copy of the '
          'conversation goes away. This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete host'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    SafeLog.event(
      'host.delete',
      fields: {
        'host': id,
        'repos': impact.repos,
        'chats': impact.chats,
        'messages': impact.messages,
      },
    );
    await ref.read(secureStoreProvider).clearHostPassword(id);
    await ref.read(appDatabaseProvider).deleteHost(id);
    // Drop pooled connections / cached tool paths for a host that is gone.
    ref.read(sshServiceProvider).invalidate(id);
    ref.invalidate(hostsListProvider);
    ref.invalidate(agentsTreeProvider);
    _pristine = _snapshot();
    if (mounted) context.pop();
  }

  @override
  void dispose() {
    _alias.dispose();
    _hostname.dispose();
    _username.dispose();
    _port.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final jumpCandidates = _allHosts
        .where((h) => h.id != _existing?.id)
        .toList(growable: false);

    final passwordHint = _hasStoredPassword && !_passwordDirty
        ? 'Stored · leave blank to keep, or type a new one'
        : null;

    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final discard = await _confirmDiscard();
        if (!discard || !context.mounted) return;
        _pristine = _snapshot();
        context.pop();
      },
      child: Scaffold(
      appBar: AppBar(
        title: Text(_existing == null ? 'Add host' : 'Edit host'),
        actions: [
          if (_existing != null)
            IconButton(
              icon: const Icon(Icons.delete_outline),
              onPressed: _saving ? null : _delete,
            ),
        ],
      ),
      body: Form(
        key: _formKey,
        onChanged: () => setState(() {}),
        child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextFormField(
            controller: _alias,
            decoration: const InputDecoration(
              labelText: 'Alias',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _hostname,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: 'Hostname',
              hintText: 'localhost or example.com',
              border: OutlineInputBorder(),
            ),
            validator: (value) {
              final text = (value ?? '').trim();
              if (text.isEmpty) return 'Hostname is required.';
              if (text.contains(RegExp(r'\s'))) {
                return 'A hostname cannot contain spaces.';
              }
              return null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _username,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: 'Username',
              border: OutlineInputBorder(),
            ),
            validator: (value) {
              final text = (value ?? '').trim();
              if (text.isEmpty) return 'Username is required.';
              if (text.contains(RegExp(r'\s'))) {
                return 'An SSH username cannot contain spaces.';
              }
              return null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _port,
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              labelText: 'Port',
              border: OutlineInputBorder(),
            ),
            // A typo'd port used to fall back to 22 without a word, so the
            // host connected to the wrong daemon and nothing said why.
            validator: (value) {
              final text = (value ?? '').trim();
              if (text.isEmpty) return 'Port is required (22 for plain SSH).';
              final port = int.tryParse(text);
              if (port == null || port < 1 || port > 65535) {
                return 'Port must be between 1 and 65535.';
              }
              return null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _password,
            obscureText: _obscurePassword,
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (_) {
              if (!_passwordDirty) setState(() => _passwordDirty = true);
            },
            decoration: InputDecoration(
              labelText: 'Password (optional)',
              hintText: passwordHint ?? 'Leave empty to use SSH key from Settings',
              helperText: _hasStoredPassword && !_passwordDirty
                  ? 'Clear the field and save to remove password auth'
                  : 'If set, this host uses password auth (no SSH key needed)',
              border: const OutlineInputBorder(),
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_hasStoredPassword || _password.text.isNotEmpty)
                    IconButton(
                      tooltip: 'Clear password',
                      onPressed: () {
                        _password.clear();
                        setState(() {
                          _passwordDirty = true;
                          _hasStoredPassword = false;
                        });
                      },
                      icon: const Icon(Icons.clear, size: 18),
                    ),
                  IconButton(
                    tooltip: _obscurePassword ? 'Show' : 'Hide',
                    onPressed: () =>
                        setState(() => _obscurePassword = !_obscurePassword),
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 18,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          InputDecorator(
            decoration: const InputDecoration(
              labelText: 'ProxyJump (optional)',
              border: OutlineInputBorder(),
              helperText:
                  'Like SSH config ProxyJump: connect via another saved host first.',
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String?>(
                isExpanded: true,
                value: jumpCandidates.any((h) => h.id == _jumpHostId)
                    ? _jumpHostId
                    : null,
                items: [
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text('None — direct connection'),
                  ),
                  ...jumpCandidates.map(
                    (h) => DropdownMenuItem<String?>(
                      value: h.id,
                      child: Text('${h.displayLabel} (${h.endpointLabel})'),
                    ),
                  ),
                ],
                onChanged: (value) => setState(() => _jumpHostId = value),
              ),
            ),
          ),
          if (jumpCandidates.isEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Save a jump host first (e.g. tunneluser@16.62.171.242), then edit this host to select it as ProxyJump.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: [
              FilledButton(
                onPressed: _saving ? null : _save,
                child: const Text('Save'),
              ),
              const SizedBox(width: 12),
              OutlinedButton(
                onPressed: _saving ? null : _test,
                child: const Text('Test'),
              ),
            ],
          ),
          if (_testResult != null) ...[
            const SizedBox(height: 16),
            SelectableText(_testResult!),
          ],
        ],
        ),
      ),
      ),
    );
  }
}
