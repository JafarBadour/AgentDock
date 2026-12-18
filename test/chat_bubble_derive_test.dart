// `ChatBubble.build` used to run four regex passes over the same message text
// on every row build — `listRefs` (allMatches), `displayText` (replaceAll of
// the same pattern), the auto-run prefix match, and `bodyTextFor`, which
// repeats the last two. On a recycled row that is per scroll frame; and
// `TranscriptView._warmMarkdown` ran `bodyTextFor` over *all* of history on
// every committed message.
import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:agenthorde/data/models/scheduled_job.dart';
import 'package:agenthorde/features/agents/transcript_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('derive', () {
    test('one pass yields body, images and the auto-run number', () {
      final text = ChatImageCodec.encodeMessage(
        text: AutoRunTag.wrap(7, 'rebuild the index'),
        images: const [
          ChatImageRef(relativePath: 'chat_images/c1/a.png', mimeType:
              'image/png'),
        ],
      );
      final derived = ChatBubble.derive(MessageRole.user, text, id: 'u1');
      expect(derived.body, 'rebuild the index');
      expect(derived.autoNumber, 7);
      expect(derived.images.single.relativePath, 'chat_images/c1/a.png');
      // The documented contract of bodyTextFor is unchanged.
      expect(ChatBubble.bodyTextFor(MessageRole.user, text), derived.body);
    });

    test('an agent reply carries no images or auto-run number', () {
      final derived = ChatBubble.derive(
        MessageRole.assistant,
        'two files changed',
        id: 'a1',
      );
      expect(derived.body, 'two files changed');
      expect(derived.images, isEmpty);
      expect(derived.autoNumber, isNull);
    });

    test('an id memoizes the whole derivation', () {
      const text = 'nothing special here';
      final first = ChatBubble.derive(MessageRole.user, text, id: 'memo-1');
      final second = ChatBubble.derive(MessageRole.user, text, id: 'memo-1');
      expect(identical(first, second), isTrue);
    });

    test('a streamed segment that grows is not served its own prefix', () {
      // The id is stable across a streaming turn, so length is part of the key.
      final short = ChatBubble.derive(MessageRole.assistant, 'par', id: 's1');
      final long = ChatBubble.derive(MessageRole.assistant, 'partial', id:
          's1');
      expect(short.body, 'par');
      expect(long.body, 'partial');
    });

    test('no id still derives, just without caching', () {
      final a = ChatBubble.derive(MessageRole.user, 'live tail');
      final b = ChatBubble.derive(MessageRole.user, 'live tail');
      expect(a.body, b.body);
      expect(identical(a, b), isFalse);
    });
  });

  group('attachment paths', () {
    testWidgets('a known documents dir resolves on the first frame',
        (tester) async {
      // This used to be an `await getApplicationDocumentsDirectory()` — a
      // platform-channel round trip — plus a setState, on every row with an
      // attachment that scrolled in.
      ChatDocumentsDir.debugPath = '/tmp/agenthorde-test-docs';
      addTearDown(() => ChatDocumentsDir.debugPath = null);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          home: Scaffold(
            body: ChatBubble(
              role: MessageRole.user,
              messageId: 'u-img',
              text: ChatImageCodec.encodeMessage(
                text: 'look at this',
                images: const [
                  ChatImageRef(
                    relativePath: 'chat_images/c1/a.png',
                    mimeType: 'image/png',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // No placeholder frame: the thumbnail widget is already there (the file
      // is missing, so it falls through to the broken-image builder).
      expect(find.byIcon(Icons.image_outlined), findsNothing);
      expect(find.text('look at this'), findsOneWidget);
    });
  });
}
