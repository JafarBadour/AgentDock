import 'package:flutter/material.dart';

/// What the connection sheet was asked to do.
enum ChatConnectionAction {
  /// Abandon a connect that is still running.
  cancel,
  connect,

  /// Drop the SSH bridge and attach again; the worker keeps running.
  forceReconnect,

  /// Detach this device only.
  disconnect,

  /// Mint `session/new` so newly deployed MCP tools attach.
  newSession,

  /// Stop the daemon on the host.
  stopAdsm,
}

/// The chat's connect/disconnect controls.
///
/// A plain picker: it reports what the user chose and does none of it, so the
/// screen keeps every decision that touches a session.
Future<ChatConnectionAction?> showChatConnectionSheet(
  BuildContext context, {
  required bool connecting,
  required bool connected,
  required String hostLabel,
  required String? status,
}) {
  return showModalBottomSheet<ChatConnectionAction>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                connecting
                    ? (status ?? 'Connecting…')
                    : connected
                    ? 'Agent connected'
                    : 'Agent disconnected',
              ),
              subtitle: Text(hostLabel),
            ),
            if (connecting)
              ListTile(
                leading: Icon(
                  Icons.stop_circle_outlined,
                  color: Theme.of(ctx).colorScheme.error,
                ),
                title: const Text('Cancel connecting'),
                onTap: () => Navigator.pop(ctx, ChatConnectionAction.cancel),
              ),
            if (!connected && !connecting)
              ListTile(
                leading: const Icon(Icons.link),
                title: const Text('Connect'),
                onTap: () => Navigator.pop(ctx, ChatConnectionAction.connect),
              ),
            if (connected)
              ListTile(
                leading: const Icon(Icons.link_off),
                title: const Text('Disconnect this chat'),
                onTap: () =>
                    Navigator.pop(ctx, ChatConnectionAction.disconnect),
              ),
            ListTile(
              leading: const Icon(Icons.restart_alt),
              title: const Text('Force reconnect'),
              subtitle: const Text(
                'Drops the SSH bridge and attaches again — the agent '
                'keeps running on the host',
              ),
              onTap: () =>
                  Navigator.pop(ctx, ChatConnectionAction.forceReconnect),
            ),
            ListTile(
              leading: const Icon(Icons.refresh),
              title: const Text('Start a new session'),
              subtitle: const Text(
                'Fresh ACP session so newly added MCP tools attach',
              ),
              onTap: () => Navigator.pop(ctx, ChatConnectionAction.newSession),
            ),
            ListTile(
              leading: Icon(
                Icons.power_settings_new,
                color: Theme.of(ctx).colorScheme.error,
              ),
              title: const Text('Turn off ADSM'),
              subtitle: const Text('Stops the daemon on this host'),
              onTap: () => Navigator.pop(ctx, ChatConnectionAction.stopAdsm),
            ),
          ],
        ),
      );
    },
  );
}

/// Turning ADSM off stops every chat on the host, so it asks first.
Future<bool> confirmStopAdsm(BuildContext context, String hostLabel) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Turn off ADSM?'),
      content: Text(
        'Stops the ADSM daemon on $hostLabel. '
        'Open chats disconnect until you reconnect.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Turn off'),
        ),
      ],
    ),
  );
  return ok == true;
}
