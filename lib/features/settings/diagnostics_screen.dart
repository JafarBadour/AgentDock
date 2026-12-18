import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/secure/safe_log.dart';
import '../agents/chat_markdown.dart' show monoFamily, monoPackage;

/// The redacted event log this build kept in memory.
///
/// Release builds used to discard every log line, so the only evidence of an
/// incident lived in sshd logs on somebody else's machine. This is the way a
/// user hands that evidence over without a debug build.
class DiagnosticsScreen extends StatefulWidget {
  const DiagnosticsScreen({super.key});

  static Future<void> open(BuildContext context) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const DiagnosticsScreen()),
    );
  }

  @override
  State<DiagnosticsScreen> createState() => _DiagnosticsScreenState();
}

class _DiagnosticsScreenState extends State<DiagnosticsScreen> {
  late String _text = SafeLog.diagnosticsText();
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _refresh() => setState(() => _text = SafeLog.diagnosticsText());

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Diagnostics copied')),
    );
  }

  Future<void> _share() async {
    await SharePlus.instance.share(
      ShareParams(text: _text, subject: 'AgentHorde diagnostics'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lines = _text.isEmpty ? const <String>[] : _text.split('\n');

    return Scaffold(
      appBar: AppBar(
        title: const Text('Diagnostics'),
        actions: [
          IconButton(
            tooltip: 'Copy diagnostics',
            onPressed: _text.isEmpty ? null : _copy,
            icon: const Icon(Icons.copy_all_outlined),
          ),
          IconButton(
            tooltip: 'Share diagnostics',
            onPressed: _text.isEmpty ? null : _share,
            icon: const Icon(Icons.ios_share),
          ),
          IconButton(
            tooltip: 'Refresh',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: Text(
              '${lines.length} events · keys, passwords and private keys are '
              'stripped before anything reaches this list.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: lines.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(28),
                      child: Text(
                        'Nothing logged yet in this run.',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    itemCount: lines.length,
                    itemBuilder: (_, i) => Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        lines[i],
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: monoFamily,
                          package: monoPackage,
                          fontSize: 11.5,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
