// Expanding a tool used to lay out up to 180 KB — the cap
// [ToolCallState.formatOpaque] applies — in one SelectableLinkify, behind a
// 220 px window that shows about twenty lines. One text layout plus a URL
// regex pass over 180 000 characters, on the UI isolate, to paint 20 lines.
import 'package:agenthorde/data/models/tool_call_state.dart';
import 'package:agenthorde/features/agents/tool_call_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ToolCallState _tool(String output) => ToolCallState(
  toolCallId: 't1',
  title: 'Bash',
  kind: 'execute',
  status: 'completed',
  rawInput: '{"command":"./build.sh"}',
  rawOutput: output,
);

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  group('clipToolText', () {
    test('short output is handed through untouched', () {
      const text = 'exit 0\nall good';
      expect(identical(clipToolText(text), text), isTrue);
    });

    test('long output keeps a head and a tail', () {
      // The tail is the point: a failing command puts its error at the end,
      // so head-only clipping hides exactly what the user expanded to read.
      final text =
          '${'HEAD' * 2000}\nmiddle\n${'x' * 100000}\nERROR: build failed';
      final clipped = clipToolText(text);
      expect(clipped.length, lessThan(kInlineToolTextBytes + 64));
      expect(clipped, startsWith('HEAD'));
      expect(clipped, endsWith('ERROR: build failed'));
      expect(clipped, contains('more characters'));
    });

    test('output exactly at the budget is not clipped', () {
      final text = 'y' * kInlineToolTextBytes;
      expect(clipToolText(text).length, kInlineToolTextBytes);
    });
  });

  group('tool card', () {
    testWidgets('a huge payload is clipped inline with a route to the rest',
        (tester) async {
      final output = List.generate(6000, (i) => 'line $i').join('\n');
      expect(output.length, greaterThan(kInlineToolTextBytes * 8));

      await tester.pumpWidget(_host(ToolCallCard(tool: _tool(output))));
      await tester.pump();
      await tester.tap(find.byType(InkWell).first);
      await tester.pumpAndSettle();

      expect(find.textContaining('Show full output'), findsOneWidget);
      // The transcript row never holds the whole payload.
      final inline = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .join();
      expect(inline.contains('line 3000'), isFalse);

      await tester.tap(find.textContaining('Show full output'));
      await tester.pumpAndSettle();
      expect(find.byType(ToolOutputScreen), findsOneWidget);
      // A ListView.builder — the first lines are laid out, the rest are not.
      expect(find.textContaining('line 0'), findsWidgets);
      expect(find.text('line 5999'), findsNothing);
    });

    testWidgets('a small payload shows in full with no extra route',
        (tester) async {
      await tester.pumpWidget(
        _host(ToolCallCard(tool: _tool('exit 0\nnothing to do'))),
      );
      await tester.pump();
      await tester.tap(find.byType(InkWell).first);
      await tester.pumpAndSettle();

      expect(find.textContaining('exit 0'), findsOneWidget);
      expect(find.textContaining('Show full output'), findsNothing);
    });
  });
}
