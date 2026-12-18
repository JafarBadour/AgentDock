// The timestamp and copy buttons inside a user bubble were #8B8B93 on
// #2F2742 — 4.17:1, under AA for the 11 px text they are used for. The grey
// was picked against the canvas (#1C1C1F), where it is fine; the user pill is
// lighter, so it alone needed a lighter meta colour.
import 'dart:math' as math;

import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/features/agents/transcript_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

double _channel(int c) {
  final s = c / 255;
  return s <= 0.03928 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4) as double;
}

double _luminance(Color c) =>
    0.2126 * _channel((c.r * 255).round()) +
    0.7152 * _channel((c.g * 255).round()) +
    0.0722 * _channel((c.b * 255).round());

/// WCAG 2.1 contrast ratio.
double _contrast(Color fg, Color bg) {
  final a = _luminance(fg);
  final b = _luminance(bg);
  final light = math.max(a, b);
  final dark = math.min(a, b);
  return (light + 0.05) / (dark + 0.05);
}

void main() {
  test('the old meta grey really was below AA on the user pill', () {
    // Pins the regression this guards: if someone "simplifies" back to
    // chatMeta inside the pill, the next test fails for a known reason.
    expect(
      _contrast(AppColors.chatMeta, AppColors.bubbleUser),
      lessThan(4.5),
    );
  });

  test('user-bubble meta clears AA on the pill', () {
    expect(
      _contrast(AppColors.chatMetaOnBubble, AppColors.bubbleUser),
      greaterThanOrEqualTo(4.5),
    );
  });

  test('agent rows keep the canvas grey, which was always fine', () {
    expect(
      _contrast(AppColors.chatMeta, AppColors.surface),
      greaterThanOrEqualTo(4.5),
    );
  });

  testWidgets('a user bubble paints its timestamp with the pill colour',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ChatBubble(
            role: MessageRole.user,
            text: 'ship it',
            messageId: 'u1',
            at: DateTime(2026, 12, 18, 9, 41),
          ),
        ),
      ),
    );
    await tester.pump();
    final clock = tester.widget<Text>(find.text('09:41'));
    expect(clock.style?.color, AppColors.chatMetaOnBubble);
  });

  testWidgets('an agent bubble keeps the canvas grey', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: ChatBubble(
            role: MessageRole.assistant,
            text: 'done',
            messageId: 'a1',
            at: DateTime(2026, 12, 18, 9, 42),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester.widget<Text>(find.text('09:42')).style?.color,
      AppColors.chatMeta,
    );
  });
}
