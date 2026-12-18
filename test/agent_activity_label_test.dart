// The one line over the transcript that says what the agent is doing.
//
// Its order of preference is a product decision — a polling wait is the state
// a user would otherwise read as "stuck", and a fan-out of subagents is named
// as such because "Working · 7 tools" reads like something has gone wrong —
// and it had no test while it lived inside the chat screen's `build`.
import 'package:agenthorde/data/models/explore_stats.dart';
import 'package:agenthorde/data/models/tool_call_state.dart';
import 'package:agenthorde/features/agents/agent_activity_label.dart';
import 'package:agenthorde/features/agents/agent_status_indicators.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ToolCallState _tool(
  String id, {
  String title = 'Read',
  String kind = 'read',
  String status = 'in_progress',
}) => ToolCallState(
  toolCallId: id,
  title: title,
  kind: kind,
  status: status,
);

Widget _host(Widget child) =>
    MaterialApp(home: Scaffold(body: Builder(builder: (context) => child)));

void main() {
  group('what it says', () {
    test('nothing running at all is Thinking', () {
      expect(
        activityText(active: const [], activityLabel: null,
            sendingToHost: false),
        'Thinking',
      );
    });

    test('one tool is named', () {
      expect(
        activityText(
          active: [_tool('t1', title: 'Read lib/main.dart')],
          activityLabel: null,
          sendingToHost: false,
        ),
        'Read lib/main.dart',
      );
    });

    test('a fan-out of subagents is counted as subagents', () {
      // "Working · 4 tools" reads like something has gone wrong.
      final agents = [
        for (var i = 0; i < 4; i++) _tool('t$i', kind: 'task', title: 'Task'),
      ];
      expect(
        activityText(
          active: agents,
          activityLabel: null,
          sendingToHost: false,
        ),
        '4 subagents working',
      );
    });

    test('a mixed fan-out falls back to a tool count', () {
      final mixed = [
        _tool('t0', kind: 'task', title: 'Task'),
        _tool('t1', kind: 'read'),
        _tool('t2', kind: 'read'),
      ];
      final text = activityText(
        active: mixed,
        activityLabel: null,
        sendingToHost: false,
      );
      expect(text, 'Working · 3 tools');
    });

    test("the agent's own label beats anything derived", () {
      expect(
        activityText(
          active: [_tool('t1'), _tool('t2')],
          activityLabel: 'Compacting conversation',
          sendingToHost: false,
        ),
        'Compacting conversation',
      );
    });

    test('a send in flight says so, and keeps a real label if there is one',
        () {
      expect(
        activityText(active: const [], activityLabel: null,
            sendingToHost: true),
        'Sending to host…',
      );
      expect(
        activityText(
          active: const [],
          activityLabel: 'Waiting for the worker',
          sendingToHost: true,
        ),
        'Waiting for the worker',
      );
    });
  });

  group('rendering', () {
    testWidgets('a polling wait wins over everything else', (tester) async {
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => streamingActivityLabel(
              theme: Theme.of(context),
              explore: const ExploreStats(files: {'a.dart'}, searchCount: 1),
              active: [
                _tool('t1', kind: 'bash', title: 'Until CI is green'),
                _tool('t2'),
              ],
              activityLabel: 'Thinking hard',
              sendingToHost: false,
            ),
          ),
        ),
      );
      await tester.pump();
      // The shell dump is not the title: a polling row names the job.
      expect(find.text('Waiting on remote job · Polling…'), findsOneWidget);
    });

    testWidgets('explore stats beat a plain tool count', (tester) async {
      await tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => streamingActivityLabel(
              theme: Theme.of(context),
              explore: const ExploreStats(
                files: {'a.dart', 'b.dart'},
                searchCount: 4,
              ),
              active: [_tool('t1'), _tool('t2')],
              activityLabel: null,
              sendingToHost: false,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(ExploreStatsLabel), findsOneWidget);
    });

    testWidgets('an ellipsis is added once, never twice', (tester) async {
      Future<void> pumpLabel(String? label) => tester.pumpWidget(
        _host(
          Builder(
            builder: (context) => streamingActivityLabel(
              theme: Theme.of(context),
              explore: const ExploreStats(),
              active: const [],
              activityLabel: label,
              sendingToHost: false,
            ),
          ),
        ),
      );

      await pumpLabel('Compacting');
      await tester.pump();
      expect(find.text('Compacting…'), findsOneWidget);

      await pumpLabel('Compacting…');
      await tester.pump();
      expect(find.text('Compacting…'), findsOneWidget);

      await pumpLabel('Compacting...');
      await tester.pump();
      expect(find.text('Compacting...'), findsOneWidget);
    });
  });
}
