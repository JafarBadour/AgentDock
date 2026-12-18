import 'package:flutter/material.dart';

import '../../data/models/agent_provider.dart';
import '../../services/chat_connect_coordinator.dart';
import '../../services/ssh_service.dart';
import 'agent_setup_guide.dart';

/// The strip between the toolbar and the transcript that says why the agent
/// is not answering.
///
/// Two shapes for one message. A setup failure (no tmux, agent not installed)
/// gets the full guide, because the user has to go and do something on the
/// host. Everything else gets one compact line — connect errors are nested
/// JSON-RPC dumps and a red half-screen over the conversation helps nobody —
/// with the whole text one tap away.
class ChatConnectionBanner extends StatelessWidget {
  const ChatConnectionBanner({
    super.key,
    required this.message,
    required this.provider,
    required this.setupGuide,
    required this.showSetupGuide,
    required this.connected,
    required this.connecting,
    required this.reauthInFlight,
    required this.onShowFull,
    required this.onRetry,
    required this.onConnectionControls,
    required this.onReauth,
    required this.onDismiss,
  });

  /// Already trimmed and known non-empty: a whitespace-only error used to open
  /// the banner as an empty red strip.
  final String message;
  final AgentProvider provider;
  final String setupGuide;

  /// Show the long-form guide rather than the one-line strip.
  final bool showSetupGuide;

  final bool connected;
  final bool connecting;
  final bool reauthInFlight;

  final void Function(String full) onShowFull;
  final VoidCallback onRetry;
  final VoidCallback onConnectionControls;
  final VoidCallback onReauth;
  final VoidCallback onDismiss;

  /// True when [message] reads as a setup problem on the host.
  static bool looksLikeSetupFailure(String message) {
    final err = message.toLowerCase();
    return err.contains('tmux') || err.contains('not installed');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (showSetupGuide) {
      return ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.38,
        ),
        child: SingleChildScrollView(
          child: AgentSetupErrorBanner(
            message: message,
            setupGuide: setupGuide,
            onDismiss: onDismiss,
          ),
        ),
      );
    }
    return Material(
      color: theme.colorScheme.errorContainer.withValues(alpha: 0.9),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 2, 0, 2),
        child: Row(
          children: [
            Icon(
              Icons.error_outline,
              size: 18,
              color: theme.colorScheme.onErrorContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: InkWell(
                onTap: () => onShowFull(message),
                child: Text(
                  compactConnectError(message, provider: provider),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
            if (!connected)
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: connecting ? null : onRetry,
                child: const Text('Retry'),
              ),
            IconButton(
              tooltip: 'Connection controls',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                Icons.power_settings_new,
                size: 20,
                color: theme.colorScheme.onErrorContainer,
              ),
              onPressed: onConnectionControls,
            ),
            if (isAgentAuthFailureText(message))
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: (connecting || reauthInFlight) ? null : onReauth,
                child: const Text('Reauth'),
              ),
            IconButton(
              tooltip: 'Dismiss',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                Icons.close,
                size: 18,
                color: theme.colorScheme.onErrorContainer,
              ),
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

/// "Message queued — connecting…": a send that landed before the bridge did.
///
/// Edit hands the message back to the composer, which is the only way out of
/// a connect that is not going to finish.
class QueuedSendBanner extends StatelessWidget {
  const QueuedSendBanner({
    super.key,
    required this.connectState,
    required this.connecting,
    required this.connectStatus,
    required this.queued,
    required this.onEdit,
  });

  /// Bring-up progress; the banner's text follows it without rebuilding the
  /// screen.
  final Listenable connectState;
  final bool Function() connecting;
  final String? Function() connectStatus;

  /// False when nothing is parked — the banner takes no height at all.
  final bool Function() queued;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: connectState,
      builder: (context, _) {
        if (!queued()) return const SizedBox.shrink();
        return Material(
          color: theme.colorScheme.surfaceContainerHighest.withValues(
            alpha: 0.7,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
            child: Row(
              children: [
                Icon(
                  Icons.schedule,
                  size: 16,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    connecting()
                        ? 'Message queued — ${connectStatus() ?? 'connecting…'}'
                        : 'Message queued — waiting for host',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: onEdit,
                  child: const Text('Edit'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
