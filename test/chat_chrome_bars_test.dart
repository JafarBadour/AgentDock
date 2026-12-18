// The two strips that sit between the transcript and the composer.
//
// Permission bar: "Always" widens this agent's permissions for the rest of the
// session, and the bar used to elide the title *and* the command to one line
// each with nothing tappable but the buttons — so the only way to find out
// what you were approving was to approve it.
//
// Queue bar: it lived in the body Column with no height bound, so ~8 queued
// follow-ups plus the keyboard squeezed the transcript to 0 px and overflowed.
import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/app/platform_layout.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/features/agents/outbound_queue_bar.dart';
import 'package:agenthorde/features/agents/permission_prompt_bar.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _longTitle =
    'Run a command that rewrites every generated file under the build '
    'directory and then re-runs the whole integration suite';
const _longCommand =
    'bash -lc "rm -rf build && flutter build macos --release && '
    './scripts/run-integration.sh --all --retries 3"';

PendingPermissionRequest _request({
  String title = _longTitle,
  String? description = _longCommand,
}) => PendingPermissionRequest(
  requestId: 'req-1',
  title: title,
  description: description,
  options: const [
    PermissionOption(
      optionId: 'allow-once',
      name: 'Allow once',
      kind: 'allow_once',
    ),
    PermissionOption(
      optionId: 'allow-always',
      name: 'Allow always',
      kind: 'allow_always',
    ),
    PermissionOption(
      optionId: 'reject-once',
      name: 'Reject',
      kind: 'reject_once',
    ),
  ],
);

Widget _host(Widget child, {double width = 390}) => MaterialApp(
  theme: buildAppTheme(),
  home: Scaffold(
    backgroundColor: AppColors.deep,
    body: Center(
      child: SizedBox(width: width, child: child),
    ),
  ),
);

ChatMessage _queued(String id, String content) => ChatMessage(
  id: id,
  chatId: 'c1',
  role: MessageRole.user,
  content: content,
  createdAt: DateTime(2026, 12, 18, 9),
);

/// Painted height of the widget's title [Text], via its render box.
double _titleHeight(WidgetTester tester) =>
    tester.getSize(find.text(_longTitle)).height;

void main() {
  group('permission bar', () {
    testWidgets('tapping the text expands the title and command in place',
        (tester) async {
      await tester.pumpWidget(
        _host(PermissionPromptBar(request: _request(), onSelect: (_) {})),
      );
      await tester.pump();

      final collapsed = _titleHeight(tester);

      await tester.tap(find.text(_longTitle));
      await tester.pump();

      // Same text, more lines — read in place, not in a dialog.
      expect(_titleHeight(tester), greaterThan(collapsed));
      expect(find.text(_longCommand), findsOneWidget);
      // The affordance hint goes away once it has been used.
      expect(find.textContaining('Tap to read it all'), findsNothing);

      // And it collapses again.
      await tester.tap(find.text(_longTitle));
      await tester.pump();
      expect(_titleHeight(tester), collapsed);
    });

    testWidgets('the command preview stays under the title when collapsed',
        (tester) async {
      await tester.pumpWidget(
        _host(PermissionPromptBar(request: _request(), onSelect: (_) {})),
      );
      await tester.pump();
      final title = tester.getTopLeft(find.text(_longTitle));
      final command = tester.getTopLeft(find.text(_longCommand));
      expect(command.dy, greaterThan(title.dy));
    });

    testWidgets('long-press opens the whole request as a sheet',
        (tester) async {
      String? chosen;
      await tester.pumpWidget(
        _host(
          PermissionPromptBar(
            request: _request(),
            onSelect: (id) => chosen = id,
          ),
        ),
      );
      await tester.pump();

      await tester.longPress(find.text(_longTitle));
      await tester.pumpAndSettle();
      expect(find.text('Permission request'), findsOneWidget);
      // Full option names, one full-width button each.
      expect(find.text('Allow always'), findsOneWidget);

      await tester.tap(find.text('Allow always'));
      await tester.pumpAndSettle();
      expect(chosen, 'allow-always');
    });

    testWidgets('a new request is never pre-expanded', (tester) async {
      await tester.pumpWidget(
        _host(PermissionPromptBar(request: _request(), onSelect: (_) {})),
      );
      await tester.pump();
      await tester.tap(find.text(_longTitle));
      await tester.pump();
      final expanded = _titleHeight(tester);

      await tester.pumpWidget(
        _host(
          PermissionPromptBar(
            request: PendingPermissionRequest(
              requestId: 'req-2',
              title: _longTitle,
              description: _longCommand,
              options: _request().options,
            ),
            onSelect: (_) {},
          ),
        ),
      );
      await tester.pump();
      expect(_titleHeight(tester), lessThan(expanded));
    });

    testWidgets('a narrow shell puts the buttons on their own row',
        (tester) async {
      await tester.pumpWidget(
        _host(
          PermissionPromptBar(request: _request(), onSelect: (_) {}),
          width: 360,
        ),
      );
      await tester.pump();
      // Buttons below the text, not squeezed beside it.
      expect(
        tester.getTopLeft(find.text('Always')).dy,
        greaterThan(tester.getBottomLeft(find.text(_longCommand)).dy - 1),
      );
      expect(find.text('Allow'), findsOneWidget);
      expect(find.text('Deny'), findsOneWidget);
    });

    test('a phone gets 44 px option buttons, desktop the compact strip', () {
      // 28 px with `shrinkWrap` put the most consequential button in the app
      // under every platform's minimum touch target.
      expect(PermissionPromptBar.buttonMinHeight(desktop: false), 44);
      expect(PermissionPromptBar.buttonMinHeight(desktop: true), 30);
    });

    testWidgets('the buttons are painted at that height', (tester) async {
      await tester.pumpWidget(
        _host(PermissionPromptBar(request: _request(), onSelect: (_) {})),
      );
      await tester.pump();
      // `useDesktopShell` reads the real platform, so assert the rule rather
      // than the test host's answer.
      final expected = PermissionPromptBar.buttonMinHeight(
        desktop: useDesktopShell(),
      );
      for (final label in ['Allow', 'Always', 'Deny']) {
        final button = find
            .ancestor(
              of: find.text(label),
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            )
            .first;
        expect(
          tester.getSize(button).height,
          greaterThanOrEqualTo(expected),
          reason: '$label is under the minimum target',
        );
      }
    });

    testWidgets('a request with no options at all still offers both answers',
        (tester) async {
      // A peer that sends none would otherwise leave an approval prompt with
      // nothing to approve it with, and the turn waits forever.
      final picked = <String>[];
      await tester.pumpWidget(
        _host(
          PermissionPromptBar(
            request: PendingPermissionRequest(
              requestId: 'req-bare',
              title: 'Allow this action?',
              options: const [],
            ),
            onSelect: picked.add,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Allow'), findsOneWidget);
      expect(find.text('Deny'), findsOneWidget);
      await tester.tap(find.text('Allow'));
      expect(picked, ['allow-once']);
    });

    testWidgets('every option still reports its own id', (tester) async {
      final picked = <String>[];
      await tester.pumpWidget(
        _host(
          PermissionPromptBar(
            request: _request(),
            onSelect: picked.add,
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Allow'));
      await tester.tap(find.text('Always'));
      await tester.tap(find.text('Deny'));
      expect(picked, ['allow-once', 'allow-always', 'reject-once']);
    });
  });

  group('queue bar', () {
    testWidgets('caps the inline list and hides the rest behind "+N more"',
        (tester) async {
      final queue = [
        for (var i = 0; i < 8; i++) _queued('q$i', 'Follow-up number $i'),
      ];
      await tester.pumpWidget(
        _host(
          OutboundQueueBar(
            queue: queue,
            busy: true,
            onForceRun: (_) {},
            onForceRunNext: () {},
            onRemove: (_) {},
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Follow-up number 0'), findsOneWidget);
      expect(find.text('Follow-up number 1'), findsOneWidget);
      expect(find.text('Follow-up number 2'), findsNothing);
      expect(find.text('+6 more'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('eight queued follow-ups cannot grow the bar without bound',
        (tester) async {
      Future<double> heightFor(int n) async {
        await tester.pumpWidget(
          _host(
            OutboundQueueBar(
              queue: [
                for (var i = 0; i < n; i++) _queued('q$i', 'Follow-up $i'),
              ],
              busy: true,
              onForceRun: (_) {},
              onForceRunNext: () {},
              onRemove: (_) {},
            ),
          ),
        );
        await tester.pump();
        return tester.getSize(find.byType(OutboundQueueBar)).height;
      }

      final two = await heightFor(2);
      final eight = await heightFor(8);
      // Only the "+N more" row is added — not six more message rows.
      expect(eight - two, lessThan(56));
    });

    testWidgets('"+N more" opens the full queue in a sheet', (tester) async {
      final removed = <String>[];
      await tester.pumpWidget(
        _host(
          OutboundQueueBar(
            queue: [
              for (var i = 0; i < 5; i++) _queued('q$i', 'Follow-up $i'),
            ],
            busy: true,
            onForceRun: (_) {},
            onForceRunNext: () {},
            onRemove: removed.add,
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('+3 more'));
      await tester.pumpAndSettle();
      expect(find.text('5 queued messages'), findsOneWidget);
      expect(find.text('Follow-up 4'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close).last);
      await tester.pumpAndSettle();
      expect(removed, hasLength(1));
    });

    testWidgets('a short queue shows every row and no "+N more"',
        (tester) async {
      await tester.pumpWidget(
        _host(
          OutboundQueueBar(
            queue: [_queued('q0', 'Only one')],
            busy: false,
            onForceRun: (_) {},
            onForceRunNext: () {},
            onRemove: (_) {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Only one'), findsOneWidget);
      expect(find.textContaining('more'), findsNothing);
    });
  });
}
