import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/models/chat_message.dart';

/// Pending outbound prompts while the agent is still on a turn.
///
/// Only the first [_inlineLimit] are listed. This bar sat in the body
/// `Column` with no height bound, so ~8 queued follow-ups plus the keyboard
/// squeezed the transcript to 0 px and overflowed the column — the user lost
/// the conversation to the list of things they had asked about it.
@visibleForTesting
class OutboundQueueBar extends StatelessWidget {
  const OutboundQueueBar({
    super.key,
    required this.queue,
    required this.busy,
    required this.onForceRun,
    required this.onForceRunNext,
    required this.onRemove,
  });

  final List<ChatMessage> queue;
  final bool busy;
  final void Function(String id) onForceRun;
  final VoidCallback onForceRunNext;
  final void Function(String id) onRemove;

  /// Rows shown in the bar itself; the rest live behind "+N more".
  static const int _inlineLimit = 2;

  Future<void> _showAll(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(ctx).height * 0.7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(
                    '${queue.length} queued ${queue.length == 1 ? 'message' : 'messages'}',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: queue.length,
                    itemBuilder: (context, i) {
                      final m = queue[i];
                      return ListTile(
                        title: Text(
                          m.content,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextButton(
                              onPressed: () {
                                Navigator.pop(ctx);
                                onForceRun(m.id);
                              },
                              child: const Text('Run'),
                            ),
                            IconButton(
                              tooltip: 'Remove from queue',
                              onPressed: () {
                                Navigator.pop(ctx);
                                onRemove(m.id);
                              },
                              icon: const Icon(Icons.close, size: 18),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shown = queue.length <= _inlineLimit
        ? queue
        : queue.sublist(0, _inlineLimit);
    final hidden = queue.length - shown.length;
    return Material(
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  Icons.schedule,
                  size: 14,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    busy
                        ? 'Queued · agent is working'
                        : 'Queued${queue.length > 1 ? ' · ${queue.length}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: onForceRunNext,
                  child: const Text('Force run'),
                ),
              ],
            ),
            const SizedBox(height: 4),
            for (final m in shown)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        m.content,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      onPressed: () => onForceRun(m.id),
                      child: const Text('Run'),
                    ),
                    IconButton(
                      tooltip: 'Remove from queue',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => onRemove(m.id),
                      icon: const Icon(Icons.close, size: 16),
                    ),
                  ],
                ),
              ),
            if (hidden > 0)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () => unawaited(_showAll(context)),
                  child: Text('+$hidden more'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
