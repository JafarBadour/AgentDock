// Agents-list rows used to `ListenableBuilder(listenable: runtime)` straight
// onto the runtime, which notifies on every raw ACP delta — dozens a second.
// On desktop the sidebar sits beside the open chat, so one streaming reply
// rebuilt every visible row at the agent's token rate, almost always to paint
// exactly the same handful of values.
import 'package:agenthorde/features/agents/agent_row_activity.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the runtime's notification firehose.
class _Source extends ChangeNotifier {
  void fire() => notifyListeners();
}

void main() {
  test('offline agents share one value and allocate nothing', () {
    expect(AgentRowActivity.of(null), same(AgentRowActivity.idle));
    expect(AgentRowActivity.idle.working, isFalse);
    expect(AgentRowActivity.idle.live, isFalse);
  });

  test('equal activity compares equal, so a row can skip the rebuild', () {
    const a = AgentRowActivity(working: true, live: true, exploreFiles: 3);
    const b = AgentRowActivity(working: true, live: true, exploreFiles: 3);
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a, isNot(const AgentRowActivity(working: true, live: true)));
    expect(a.hasExplore, isTrue);
    expect(AgentRowActivity.idle.hasExplore, isFalse);
  });

  testWidgets('forty deltas inside one window cost one rebuild',
      (tester) async {
    final source = _Source();
    addTearDown(source.dispose);
    var working = false;
    final notifier = AgentRowActivityNotifier(
      source: source,
      read: () => AgentRowActivity(working: working, live: true),
    );
    addTearDown(notifier.dispose);

    var builds = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<AgentRowActivity>(
          valueListenable: notifier,
          builder: (context, activity, _) {
            builds++;
            return Text(activity.working ? 'working' : 'idle');
          },
        ),
      ),
    );
    final baseline = builds;

    // What a streaming reply actually looks like at the row's listener.
    working = true;
    for (var i = 0; i < 40; i++) {
      source.fire();
    }
    await tester.pump(const Duration(milliseconds: 20));
    // Still inside the window: nothing has been republished.
    expect(builds, baseline);
    expect(find.text('idle'), findsOneWidget);

    await tester.pump(AgentRowActivityNotifier.window * 2);
    expect(builds - baseline, 1);
    expect(find.text('working'), findsOneWidget);
  });

  testWidgets('a notification that changes nothing does not rebuild the row',
      (tester) async {
    final source = _Source();
    addTearDown(source.dispose);
    final notifier = AgentRowActivityNotifier(
      source: source,
      // The common case: tokens arrive, the five painted values are the same.
      read: () => const AgentRowActivity(working: true, live: true),
    );
    addTearDown(notifier.dispose);

    var builds = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<AgentRowActivity>(
          valueListenable: notifier,
          builder: (context, activity, _) {
            builds++;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    final baseline = builds;

    for (var i = 0; i < 10; i++) {
      source.fire();
      await tester.pump(AgentRowActivityNotifier.window * 2);
    }
    expect(builds, baseline);
  });

  testWidgets('no runtime means no listenable at all', (tester) async {
    AgentRowActivity? seen;
    await tester.pumpWidget(
      MaterialApp(
        home: AgentRowActivityBuilder(
          runtime: null,
          builder: (context, activity) {
            seen = activity;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(seen, same(AgentRowActivity.idle));
    // Would throw on a leaked timer or listener.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    expect(tester.takeException(), isNull);
  });
}
