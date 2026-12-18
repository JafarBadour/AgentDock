import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/platform_layout.dart';
import '../archon/archon_activity_panel.dart';
import '../archon/archon_managed_panel.dart';
import '../archon/archon_settings.dart';

/// The chat's app bar: name, what it is attached to, and the controls that
/// act on the whole conversation.
///
/// The status line under the title changes far more often than anything else
/// in the bar — a streaming turn rewrites it several times a second — so it
/// is the only part wired to [chromeEpoch], and the connect indicator is the
/// only part wired to [connectState].
class ChatTitleBar extends StatelessWidget implements PreferredSizeWidget {
  const ChatTitleBar({
    super.key,
    required this.title,
    required this.subtitle,
    required this.chromeEpoch,
    required this.onRename,
    required this.connectState,
    required this.connecting,
    required this.connectStatus,
    required this.reconnecting,
    required this.reconnectAttempts,
    required this.connected,
    required this.hasHostStatus,
    required this.onConnectTap,
    this.onProjectFiles,
    this.onTerminal,
    this.onFork,
    this.forking = false,
    this.archon = false,
  });

  final String title;

  /// Repo, provider and live status — read at paint time so a status change
  /// does not have to rebuild the screen.
  final String Function() subtitle;
  final Listenable chromeEpoch;
  final VoidCallback onRename;

  /// Bring-up progress (spinner + tooltip).
  final Listenable connectState;
  final bool Function() connecting;
  final String? Function() connectStatus;
  final bool reconnecting;
  final int reconnectAttempts;
  final bool connected;

  /// True when the session can report host-side health (an ADSM bridge).
  final bool hasHostStatus;
  final VoidCallback onConnectTap;

  /// Null when this chat has no project on a host to open.
  final VoidCallback? onProjectFiles;
  final VoidCallback? onTerminal;

  /// Null for Archon — forking it would make a second manager, and there is
  /// one.
  final VoidCallback? onFork;
  final bool forking;

  /// Archon's own controls: who it looks after, and how it speaks.
  final bool archon;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppBar(
      automaticallyImplyLeading: !useDesktopShell(context),
      title: InkWell(
        onTap: onRename,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.edit_outlined,
                    size: 14,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
              ListenableBuilder(
                listenable: chromeEpoch,
                builder: (context, _) {
                  return Text(
                    subtitle(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  );
                },
              ),
            ],
          ),
        ),
      ),
      actions: [
        if (onProjectFiles != null)
          IconButton(
            tooltip: 'Project files',
            onPressed: onProjectFiles,
            icon: const Icon(Icons.folder_open_outlined),
          ),
        if (onTerminal != null)
          IconButton(
            tooltip: 'Terminal in project',
            onPressed: onTerminal,
            icon: const Icon(Icons.terminal),
          ),
        // Archon's own controls: who it looks after, and how it speaks.
        if (archon) ...[
          IconButton(
            tooltip: 'What Archon did',
            icon: const Icon(Icons.history),
            onPressed: () => unawaited(ArchonActivityPanel.show(context)),
          ),
          IconButton(
            tooltip: 'Auto-managed agents',
            icon: const Icon(Icons.checklist_outlined),
            onPressed: () => unawaited(ArchonManagedPanel.show(context)),
          ),
          IconButton(
            tooltip: 'Archon settings',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => unawaited(ArchonSettingsSheet.show(context)),
          ),
        ],
        // Forking Archon would make a second manager; there is one.
        if (onFork != null)
          IconButton(
            tooltip: 'Fork agent — new agent, same context',
            onPressed: forking ? null : onFork,
            icon: forking
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.call_split),
          ),
        ListenableBuilder(
          listenable: connectState,
          builder: (context, _) {
            final isConnecting = connecting();
            final status = connectStatus();
            return Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isConnecting || reconnecting)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: Tooltip(
                      message:
                          status ?? 'Reconnecting ($reconnectAttempts)…',
                      child: const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  ),
                IconButton(
                  tooltip: isConnecting
                      ? (status ?? 'Connecting — tap for controls')
                      : reconnecting
                      ? 'Reconnecting — tap for controls'
                      : hasHostStatus
                      ? 'ADSM host status'
                      : connected
                      ? 'Agent live — keeps running on the host if you disconnect'
                      : 'Connect agent',
                  onPressed: onConnectTap,
                  icon: Icon(
                    isConnecting || reconnecting
                        ? Icons.power_settings_new
                        : connected
                        ? Icons.sensors
                        : Icons.link,
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }
}
