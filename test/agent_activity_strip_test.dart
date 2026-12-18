import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/features/agents/agent_activity_strip.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child) => MaterialApp(
  theme: buildAppTheme(),
  home: Scaffold(
    backgroundColor: AppColors.deep,
    body: Column(children: [const Spacer(), child]),
  ),
);

Material _strip(WidgetTester tester) => tester.widget<Material>(
  find.descendant(
    of: find.byType(AgentActivityStrip),
    matching: find.byType(Material),
  ),
);

void main() {
  testWidgets('working is not an error — the strip avoids the error palette', (
    tester,
  ) async {
    // The bug: a healthy agent announced its work in alarm red, because the
    // strip was filled with colorScheme.errorContainer.
    await tester.pumpWidget(
      _host(
        const AgentActivityStrip(
          animate: false,
          label: Text('Ran a command…'),
        ),
      ),
    );
    final scheme = buildAppTheme().colorScheme;
    final fill = _strip(tester).color!;
    expect(fill, isNot(scheme.error));
    expect(fill, isNot(scheme.errorContainer));
    // It wears the agent accent instead: more red would mean it drifted back.
    expect(fill.b, greaterThan(fill.r));
  });

  testWidgets('the fill is opaque, so scrolling text cannot bleed through', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(const AgentActivityStrip(animate: false, label: Text('Thinking…'))),
    );
    expect(_strip(tester).color!.a, 1.0);
  });

  testWidgets('keeps a fixed height whatever the label', (tester) async {
    await tester.pumpWidget(
      _host(
        const AgentActivityStrip(
          animate: false,
          label: Text('A very long activity label that would happily wrap'),
        ),
      ),
    );
    expect(
      tester.getSize(find.byType(AgentActivityStrip)).height,
      AgentActivityStrip.height,
    );
  });

  testWidgets('shows the label it is given', (tester) async {
    await tester.pumpWidget(
      _host(
        const AgentActivityStrip(
          animate: false,
          label: Text('Exploring 8 files…'),
        ),
      ),
    );
    expect(find.text('Exploring 8 files…'), findsOneWidget);
  });

  testWidgets('it grows with the text scale instead of clipping the label', (
    tester,
  ) async {
    // The strip is one line of text inside 32 fixed pixels, so at the
    // accessibility sizes it clipped the very label that says what the agent
    // is doing. [TranscriptView.overlayHeight] has to be handed the same
    // number, or the newest transcript line hides behind the strip.
    Future<double> heightAt(double scale) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Scaffold(
              backgroundColor: AppColors.deep,
              body: Column(
                children: const [
                  Spacer(),
                  AgentActivityStrip(
                    animate: false,
                    label: Text('Ran a command…'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      return tester.getSize(find.byType(AgentActivityStrip)).height;
    }

    expect(await heightAt(1), AgentActivityStrip.height);
    final big = await heightAt(2);
    expect(big, greaterThan(AgentActivityStrip.height));
    expect(tester.takeException(), isNull);

    // And the published height matches what it actually lays out at.
    final context = tester.element(find.byType(AgentActivityStrip));
    expect(AgentActivityStrip.heightFor(context), big);
  });

  testWidgets('settles when the dots are off', (tester) async {
    await tester.pumpWidget(
      _host(const AgentActivityStrip(animate: false, label: Text('Thinking…'))),
    );
    // Would time out if a repeating ticker were still running.
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
