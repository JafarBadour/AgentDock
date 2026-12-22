// The address row: the one control in the browser the user touches most.
//
// Tapping it must open a field already holding the current URL, the host's
// history must narrow as you type, and picking a suggestion has to navigate —
// an earlier onTapOutside on the field alone closed the list mid-gesture and
// the suggestion's onTap never fired.
import 'package:agenthorde/data/models/browser_visit.dart';
import 'package:agenthorde/features/browser/browser_url_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _history = [
  BrowserVisit(
    hostId: 'h1',
    url: 'https://news.ycombinator.com/',
    title: 'Hacker News',
    visitedAt: DateTime(2026, 12, 20, 10),
  ),
  BrowserVisit(
    hostId: 'h1',
    url: 'https://grafana.box.local/d/abc',
    title: 'Dashboards',
    visitedAt: DateTime(2026, 12, 19, 10),
  ),
];

void main() {
  late List<String> submitted;

  Future<List<BrowserVisit>> suggest(String query) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return _history;
    return _history
        .where((v) =>
            v.url.toLowerCase().contains(q) ||
            v.title.toLowerCase().contains(q))
        .toList();
  }

  Widget bar({String url = 'https://example.com/'}) => MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: BrowserUrlBar(
              url: url,
              suggest: suggest,
              onSubmit: submitted.add,
            ),
          ),
        ),
      );

  setUp(() => submitted = []);

  testWidgets('tapping the address opens a field holding the current URL',
      (tester) async {
    await tester.pumpWidget(bar());
    expect(find.text('https://example.com/'), findsOneWidget);
    expect(find.byKey(const Key('browser-url-field')), findsNothing);

    await tester.tap(find.byKey(const Key('browser-url-display')));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(
      find.byKey(const Key('browser-url-field')),
    );
    expect(field.controller!.text, 'https://example.com/');
    // Selected, so the first keystroke replaces the address instead of
    // appending to it.
    expect(field.controller!.selection.start, 0);
    expect(
      field.controller!.selection.end,
      'https://example.com/'.length,
    );
  });

  testWidgets('history appears under the field and narrows as you type',
      (tester) async {
    await tester.pumpWidget(bar());
    await tester.tap(find.byKey(const Key('browser-url-display')));
    await tester.pumpAndSettle();

    expect(find.text('Hacker News'), findsOneWidget);
    expect(find.text('Dashboards'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('browser-url-field')),
      'grafana',
    );
    await tester.pumpAndSettle();
    expect(find.text('Hacker News'), findsNothing);
    expect(find.text('Dashboards'), findsOneWidget);
  });

  testWidgets('picking a suggestion navigates to it', (tester) async {
    await tester.pumpWidget(bar());
    await tester.tap(find.byKey(const Key('browser-url-display')));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Hacker News'));
    await tester.pumpAndSettle();

    expect(submitted, ['https://news.ycombinator.com/']);
    // The bar goes back to showing an address.
    expect(find.byKey(const Key('browser-url-field')), findsNothing);
  });

  testWidgets('submitting a bare host loads it over https', (tester) async {
    await tester.pumpWidget(bar());
    await tester.tap(find.byKey(const Key('browser-url-display')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('browser-url-field')),
      'box.local',
    );
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pumpAndSettle();

    expect(submitted, ['https://box.local']);
  });

  testWidgets('the clear button empties the field without closing it',
      (tester) async {
    await tester.pumpWidget(bar());
    await tester.tap(find.byKey(const Key('browser-url-display')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('browser-url-clear')));
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(
      find.byKey(const Key('browser-url-field')),
    );
    expect(field.controller!.text, isEmpty);
    expect(
      find.byKey(const Key('browser-url-field')),
      findsOneWidget,
      reason: 'clearing is for retyping; closing would waste the tap',
    );
    expect(submitted, isEmpty);
  });
}
