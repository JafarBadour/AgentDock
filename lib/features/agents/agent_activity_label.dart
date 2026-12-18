import 'package:flutter/material.dart';

import '../../data/models/explore_stats.dart';
import '../../data/models/tool_call_state.dart';
import 'agent_status_indicators.dart';

/// One line saying what the agent is doing right now, for the strip over the
/// transcript.
///
/// Order matters and is not arbitrary: a polling wait is the one state a user
/// might otherwise read as "stuck"; explore stats say more than "Working" when
/// the agent is reading its way around a repo; the agent's own activity label
/// beats anything derived; and a fan-out of subagents is named as such,
/// because "Working · 7 tools" reads like something has gone wrong.
Widget streamingActivityLabel({
  required ThemeData theme,
  required ExploreStats explore,
  required List<ToolCallState> active,
  required String? activityLabel,
  required bool sendingToHost,
}) {
  final style = theme.textTheme.bodyMedium?.copyWith(
    color: theme.colorScheme.onSurfaceVariant,
    fontWeight: FontWeight.w500,
    fontFeatures: const [FontFeature.tabularFigures()],
  );
  final polling = [
    for (final t in active)
      if (t.isPollingWait) t,
  ];
  final act = activityLabel;
  if (polling.isNotEmpty) {
    return Text(
      _ellipsized('${polling.first.displayTitle} · Polling'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
  if (explore.isNotEmpty) {
    return ExploreStatsLabel(
      files: explore.fileCount,
      searches: explore.searchCount,
      style: style,
      showEllipsis: true,
    );
  }
  return Text(
    _ellipsized(
      activityText(
        active: active,
        activityLabel: act,
        sendingToHost: sendingToHost,
      ),
    ),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: style,
  );
}

/// The text [streamingActivityLabel] shows once polling and explore stats are
/// out of the way. Pure, so the wording can be pinned by a test.
@visibleForTesting
String activityText({
  required List<ToolCallState> active,
  required String? activityLabel,
  required bool sendingToHost,
}) {
  if (sendingToHost) {
    return activityLabel?.isNotEmpty == true ? activityLabel! : 'Sending to host…';
  }
  if (activityLabel != null && activityLabel.isNotEmpty) return activityLabel;
  if (active.length == 1) return active.first.displayTitle;
  if (active.length > 1) {
    final agents = active.where((t) => t.isSubagent).length;
    return agents == active.length
        ? '$agents subagents working'
        : 'Working · ${active.length} tools';
  }
  return 'Thinking';
}

String _ellipsized(String label) =>
    label.endsWith('…') || label.endsWith('...') ? label : '$label…';
