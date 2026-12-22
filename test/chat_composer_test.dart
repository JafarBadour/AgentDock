// The composer, on its own.
//
// It used to be ~600 lines of private methods on the chat screen, so none of
// this — typing and sending, the slash menu, a pasted image, a provider the
// build cannot talk to — could be exercised without a host, a database and
// an SSH bridge.
import 'dart:io';

import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/app/platform_layout.dart';
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:agenthorde/features/agents/chat_composer.dart';
import 'package:agenthorde/features/agents/voice_dictation_controller.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _SilentRecorder implements VoiceRecorder {
  int starts = 0;

  @override
  final ValueNotifier<String> liveWords = ValueNotifier('');

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<void> start() async => starts++;

  @override
  Future<void> cancel() async {}

  @override
  Future<String> stopAndTranscribe() async => '';
}

typedef _Sent = ({String text, List<ChatImageRef> images});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;

  setUp(() {
    docs = Directory.systemTemp.createTempSync('chat-composer');
    addTearDown(() => docs.deleteSync(recursive: true));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => docs.path,
        );
  });

  final sent = <_Sent>[];
  final commands = <String>[];
  final notices = <String>[];
  var stops = 0;

  setUp(() {
    sent.clear();
    commands.clear();
    notices.clear();
    stops = 0;
  });

  late ChatComposerController controller;
  late VoiceDictationController voice;
  late _SilentRecorder recorder;

  Widget host({
    bool enabled = true,
    bool busy = false,
    bool streaming = false,
    bool connected = true,
    int queued = 0,
    bool? holdToTalkOnSend,
    String? initialText,
    double width = 390,
  }) {
    controller = ChatComposerController(
      chatId: 'c1',
      onNotice: notices.add,
      initialText: initialText,
    );
    recorder = _SilentRecorder();
    voice = VoiceDictationController(
      recorder: recorder,
      vsync: const TestVSync(),
      composer: controller.text,
      canRecord: () => enabled && !busy,
      onNotice: (message, {Duration? duration}) => notices.add(message),
    );
    addTearDown(() {
      voice.dispose();
      controller.dispose();
    });
    return MaterialApp(
      theme: buildAppTheme(),
      home: Scaffold(
        backgroundColor: AppColors.deep,
        body: Column(
          children: [
            const Spacer(),
            SizedBox(
              width: width,
              child: ChatComposer(
                controller: controller,
                voice: voice,
                runtimeState: ValueNotifier((
                  streaming: streaming,
                  connected: connected,
                  queuedCount: queued,
                )),
                enabled: enabled,
                busy: busy,
                providerLabel: 'Claude',
                connecting: () => false,
                onSubmit: (text, images) async =>
                    sent.add((text: text, images: images)),
                onSlashCommand: (raw) async => commands.add(raw),
                onStop: () async => stops++,
                holdToTalkOnSend: holdToTalkOnSend,
              ),
            ),
          ],
        ),
      ),
    );
  }

  group('typing and sending', () {
    testWidgets('typing enables send, and tapping it hands the text over',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.pump();

      // Nothing staged: the button is there but does nothing.
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(sent, isEmpty);

      await tester.enterText(find.byType(TextField), 'ship it');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();

      expect(sent.single.text, 'ship it');
      expect(sent.single.images, isEmpty);
      // The composer empties itself rather than waiting for the send to land.
      expect(controller.text.text, isEmpty);
    });

    testWidgets('surrounding whitespace is trimmed off the message',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.enterText(find.byType(TextField), '  spaced  ');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(sent.single.text, 'spaced');
    });

    testWidgets('a draft is restored into the field', (tester) async {
      await tester.pumpWidget(host(initialText: 'half a thought'));
      await tester.pump();
      expect(find.text('half a thought'), findsOneWidget);
      expect(controller.hasText, isTrue);
    });

    testWidgets('a restore puts a failed send back', (tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      controller.restore(text: 'came back', images: const []);
      await tester.pump();
      expect(find.text('came back'), findsOneWidget);
    });
  });

  group('while the agent is working', () {
    testWidgets('an empty composer offers Stop', (tester) async {
      await tester.pumpWidget(host(streaming: true));
      await tester.pump();
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.pump();
      expect(stops, 1);
      expect(sent, isEmpty);
    });

    testWidgets('typing turns Stop into Queue, and it still sends',
        (tester) async {
      await tester.pumpWidget(host(streaming: true));
      await tester.enterText(find.byType(TextField), 'and then this');
      await tester.pump();

      expect(find.byIcon(Icons.stop_rounded), findsNothing);
      await tester.tap(find.byIcon(Icons.playlist_add));
      await tester.pump();
      expect(sent.single.text, 'and then this');
      expect(stops, 0);
    });

    testWidgets('the hint says how many follow-ups are waiting',
        (tester) async {
      await tester.pumpWidget(host(streaming: true, queued: 3));
      await tester.pump();
      expect(find.text('3 follow-ups waiting — Force run is above…'),
          findsOneWidget);
    });
  });

  group('slash commands', () {
    testWidgets('a leading slash opens the menu and filters it',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.enterText(find.byType(TextField), '/');
      await tester.pump();
      expect(find.text('/compress'), findsOneWidget);
      expect(find.text('/schedule'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '/sch');
      await tester.pump();
      expect(find.text('/compress'), findsNothing);
      expect(find.text('/schedule'), findsOneWidget);
    });

    testWidgets('a space closes the menu again', (tester) async {
      await tester.pumpWidget(host());
      await tester.enterText(find.byType(TextField), '/schedule tomorrow');
      await tester.pump();
      expect(find.text('/schedule'), findsNothing);
    });

    testWidgets('picking /compress dispatches it', (tester) async {
      await tester.pumpWidget(host());
      await tester.enterText(find.byType(TextField), '/comp');
      await tester.pump();
      await tester.tap(find.text('/compress'));
      await tester.pump();
      expect(commands, ['/compress']);
      expect(sent, isEmpty);
    });

    testWidgets('picking /schedule leaves the cursor ready for an argument',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.enterText(find.byType(TextField), '/sch');
      await tester.pump();
      await tester.tap(find.text('/schedule'));
      await tester.pump();

      expect(controller.text.text, '/schedule ');
      expect(controller.text.selection.baseOffset, 10);
      expect(commands, isEmpty, reason: 'waits for the prompt');
      expect(find.text('/schedule'), findsNothing, reason: 'menu closed');
    });

    testWidgets('Send on a slash command routes to the command, not the agent',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.enterText(find.byType(TextField), '/compress');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(commands, ['/compress']);
      expect(sent, isEmpty);
    });
  });

  group('attachments', () {
    testWidgets('a pasted image is staged and sent with the text',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.pump();

      // Bytes the device cannot decode are stored as-is — the host converts.
      await tester.runAsync(
        () => controller.attachPastedImages([
          (bytes: Uint8List.fromList([1, 2, 3, 4]), name: 'pasted.png'),
        ]),
      );
      await tester.pump();
      expect(controller.images, hasLength(1));

      await tester.enterText(find.byType(TextField), 'look at this');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();

      expect(sent.single.text, 'look at this');
      expect(sent.single.images, hasLength(1));
      expect(controller.images, isEmpty);
    });

    testWidgets('an image alone is enough to send', (tester) async {
      await tester.pumpWidget(host());
      await tester.runAsync(
        () => controller.attachPastedImages([
          (bytes: Uint8List.fromList([9, 9]), name: 'only.png'),
        ]),
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(sent.single.text, isEmpty);
      expect(sent.single.images, hasLength(1));
    });

    testWidgets('the sixth image is refused with a word about it',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.runAsync(
        () => controller.attachPastedImages([
          for (var i = 0; i < 6; i++)
            (bytes: Uint8List.fromList([i]), name: 'img$i.png'),
        ]),
      );
      await tester.pump();
      expect(controller.images, hasLength(ChatImageCodec.maxImagesPerPrompt));
      expect(notices.single, contains('up to 5 images'));
    });

    testWidgets('a staged image can be taken off again', (tester) async {
      await tester.pumpWidget(host());
      await tester.runAsync(
        () => controller.attachPastedImages([
          (bytes: Uint8List.fromList([1]), name: 'a.png'),
        ]),
      );
      await tester.pump();
      controller.removeImage(0);
      await tester.pump();
      expect(controller.images, isEmpty);
    });
  });

  group('hold to talk (phone)', () {
    // The phone has one button. Nothing to send: it is a mic, and holding it
    // records with the old mic's slide-to-cancel / slide-to-lock. Something
    // to send: it is the arrow, and a tap sends. Desktop keeps the mic
    // button — holding a mouse button down to talk is nobody's habit.
    testWidgets('with nothing to send the circle is a mic and there is no '
        'second button', (tester) async {
      await tester.pumpWidget(host(holdToTalkOnSend: true));
      await tester.pump();
      expect(find.byIcon(Icons.mic_none_outlined), findsOneWidget);
      expect(find.byIcon(Icons.arrow_upward_rounded), findsNothing);
    });

    testWidgets('holding the button records; releasing stops', (tester) async {
      await tester.pumpWidget(host(holdToTalkOnSend: true));
      await tester.pump();
      final mic = find.byIcon(Icons.mic_none_outlined);
      final gesture = await tester.startGesture(tester.getCenter(mic));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await tester.pump();
      await tester.pump();
      expect(recorder.starts, 1);
      expect(voice.recording, isTrue);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(voice.recording, isFalse);
    });

    testWidgets('a tap with text sends and never opens the mic',
        (tester) async {
      await tester.pumpWidget(host(holdToTalkOnSend: true, initialText: 'hi'));
      await tester.pump();
      expect(find.byIcon(Icons.mic_none_outlined), findsNothing);
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(sent.map((s) => s.text), ['hi']);
      expect(recorder.starts, 0);
    });

    testWidgets('a tap on the empty mic explains the hold instead of '
        'recording', (tester) async {
      await tester.pumpWidget(host(holdToTalkOnSend: true));
      await tester.pump();
      await tester.tap(find.byIcon(Icons.mic_none_outlined));
      await tester.pump();
      expect(recorder.starts, 0);
      expect(notices, contains('Hold the button to dictate.'));
    });

    testWidgets('desktop keeps the separate mic button', (tester) async {
      await tester.pumpWidget(host(holdToTalkOnSend: false));
      await tester.pump();
      expect(find.byIcon(Icons.mic_none_outlined), findsOneWidget);
      expect(find.byIcon(Icons.arrow_upward_rounded), findsOneWidget);
    });
  });

  group('disabled', () {
    testWidgets('a provider this build cannot talk to takes no input',
        (tester) async {
      await tester.pumpWidget(host(enabled: false));
      await tester.pump();

      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
      // Attach is dead too, and the mic never opens.
      final attach = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.add_photo_alternate_outlined),
      );
      expect(attach.onPressed, isNull);

      await tester.tap(find.byIcon(Icons.mic_none_outlined));
      await tester.pump();
      expect(recorder.starts, 0);
    });

    testWidgets('a send already in flight shows a spinner and refuses more',
        (tester) async {
      await tester.pumpWidget(host(busy: true, initialText: 'queued up'));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(ChatComposer),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.arrow_upward_rounded), findsNothing);
    });
  });

  group('touch targets', () {
    test('a phone gets 44 px circles, desktop keeps the compact 36', () {
      // 36 px is below every platform's minimum, and the two buttons sit side
      // by side under the least accurate part of a thumb's reach.
      expect(ChatComposer.buttonSizeFor(desktop: false), 44);
      expect(ChatComposer.buttonSizeFor(desktop: true), 36);
    });

    testWidgets('mic and send are painted at that size', (tester) async {
      await tester.pumpWidget(host(initialText: 'x'));
      await tester.pump();
      // `useDesktopShell` reads the real platform, so assert against the rule
      // rather than hard-coding the test host's answer.
      final expected = ChatComposer.buttonSizeFor(
        desktop: useDesktopShell(),
      );
      double circleFor(IconData icon) => tester
          .getSize(
            find
                .ancestor(
                  of: find.byIcon(icon),
                  matching: find.byType(SizedBox),
                )
                .first,
          )
          .height;
      expect(circleFor(Icons.mic_none_outlined), expected);
      expect(circleFor(Icons.arrow_upward_rounded), expected);
    });
  });
}
