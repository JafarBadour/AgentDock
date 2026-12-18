import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/features/archon/archon_voice_bar.dart';
import 'package:agenthorde/services/archon_voice.dart';
import 'package:agenthorde/services/deepgram_service.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Same seam the service tests use: no microphone, no speaker, no device.
class _FakeRecorder implements VoiceRecorder {
  _FakeRecorder({this.permitted = true, this.captured});
  bool permitted;
  Uint8List? captured;
  bool started = false;
  bool cancelled = false;

  @override
  Future<bool> hasPermission() async => permitted;
  @override
  Future<List<VoiceInputDevice>> inputDevices() async => const [
    VoiceInputDevice(id: 'sonar', label: 'Sonar Microphone'),
    VoiceInputDevice(id: 'arctis', label: 'Arctis Microphone'),
  ];
  @override
  Future<void> start(String p, {String? deviceId}) async => started = true;
  @override
  Future<Uint8List?> stop() async => captured;
  @override
  Future<void> cancel() async => cancelled = true;
  @override
  Future<void> dispose() async {}
}

class _FakePlayer implements VoicePlayer {
  bool stopped = false;

  /// Held open so a test can look at the bar mid-playback; a player that
  /// returns at once is never observably speaking.
  final Completer<void> gate = Completer<void>();

  @override
  Future<void> play(Uint8List audio, {required String mimeType}) => gate.future;
  @override
  Future<void> stop() async {
    stopped = true;
    if (!gate.isCompleted) gate.complete();
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  String transcriptBody(String text) => jsonEncode({
    'results': {
      'channels': [
        {
          'alternatives': [
            {'transcript': text},
          ],
        },
      ],
    },
  });

  ({ArchonVoice voice, _FakeRecorder rec, _FakePlayer play, List<String> calls})
  buildVoice({
    Uint8List? captured,
    bool permitted = true,
    String transcript = 'ship it',
    int status = 200,
    Duration maxRecording = const Duration(seconds: 90),
  }) {
    final recorder = _FakeRecorder(
      permitted: permitted,
      // A default take, so every test does not have to invent audio bytes;
      // an explicit empty one means the user held the mic and said nothing.
      captured: captured ?? Uint8List.fromList([1, 2]),
    );
    final player = _FakePlayer();
    final calls = <String>[];
    final deepgram = DeepgramService(
      settings: () async => const DeepgramSettings(apiKey: 'k'),
      client: MockClient((req) async {
        calls.add(req.url.path);
        if (status != 200) return http.Response('nope', status);
        if (req.url.path == '/v1/speak') {
          return http.Response.bytes([1, 2, 3], 200);
        }
        return http.Response(transcriptBody(transcript), 200);
      }),
    );
    return (
      voice: ArchonVoice(
        deepgram: deepgram,
        recorder: recorder,
        player: player,
        tempDir: () async => '/tmp',
        maxRecording: maxRecording,
      ),
      rec: recorder,
      play: player,
      calls: calls,
    );
  }

  Future<void> pumpBar(
    WidgetTester tester, {
    required ArchonVoice voice,
    required void Function(String) onTranscribed,
    void Function(String)? onError,
    void Function(ArchonVoiceMode)? onModeChanged,
    Future<String?> Function()? readMic,
    Future<void> Function(String?)? saveMic,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          backgroundColor: AppColors.deep,
          body: Column(
            children: [
              const Spacer(),
              ArchonVoiceBar(
                voice: voice,
                animate: false,
                onTranscribed: onTranscribed,
                onError: onError,
                onModeChanged: onModeChanged,
                readMic: readMic,
                saveMic: saveMic,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<TestGesture> holdMic(WidgetTester tester) async {
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(ArchonVoiceBar.micKey)),
    );
    await tester.pumpAndSettle();
    return gesture;
  }

  testWidgets('holding the mic starts recording', (tester) async {
    final h = buildVoice();
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});

    await holdMic(tester);

    expect(h.rec.started, isTrue);
    expect(h.voice.state, ArchonVoiceState.recording);
    expect(find.textContaining('Recording'), findsOneWidget);
  });

  testWidgets('a take that runs too long is sent, not held', (tester) async {
    // Hands-free latches the mic and offers no Stop, so a turn the user
    // walked away from held the microphone open indefinitely.
    final h = buildVoice(
      transcript: 'a very long thought',
      maxRecording: const Duration(milliseconds: 50),
    );
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    await holdMic(tester);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpAndSettle();

    // Sent rather than discarded: the user did say something.
    expect(sent, ['a very long thought']);
    expect(h.voice.state, ArchonVoiceState.idle);
    expect(h.rec.cancelled, isFalse);
  });

  testWidgets('releasing transcribes and reports the text', (tester) async {
    final h = buildVoice(transcript: 'open the pull request');
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    final gesture = await holdMic(tester);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(sent, ['open the pull request']);
    expect(h.voice.state, ArchonVoiceState.idle);
  });

  testWidgets('sliding away discards the take without sending it', (
    tester,
  ) async {
    final h = buildVoice();
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    final gesture = await holdMic(tester);
    await gesture.moveBy(const Offset(-160, 0));
    await tester.pumpAndSettle();
    expect(find.textContaining('Release to discard'), findsOneWidget);

    await gesture.up();
    await tester.pumpAndSettle();

    expect(sent, isEmpty, reason: 'a cancelled take is never reported');
    expect(h.rec.cancelled, isTrue);
    expect(h.calls, isEmpty, reason: 'nothing may reach Deepgram');
    expect(h.voice.state, ArchonVoiceState.idle);
  });

  testWidgets('a failed transcription is shown and the mic returns to idle', (
    tester,
  ) async {
    final h = buildVoice(status: 500);
    final sent = <String>[];
    final errors = <String>[];
    await pumpBar(
      tester,
      voice: h.voice,
      onTranscribed: sent.add,
      onError: errors.add,
    );

    final gesture = await holdMic(tester);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(sent, isEmpty);
    expect(find.textContaining('Transcription failed'), findsOneWidget);
    expect(errors.single, contains('Transcription failed'));
    // A bar stuck on "Transcribing…" would cost the user the whole session.
    expect(h.voice.state, ArchonVoiceState.idle);
    expect(find.textContaining('Transcribing'), findsNothing);

    // The mic still works afterwards.
    final again = await holdMic(tester);
    expect(h.voice.state, ArchonVoiceState.recording);
    await again.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a refused microphone says what to allow', (tester) async {
    final h = buildVoice(permitted: false);
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});

    final gesture = await holdMic(tester);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(find.textContaining('Microphone'), findsOneWidget);
    expect(h.voice.state, ArchonVoiceState.idle);
  });

  testWidgets('releasing without speaking reports nothing', (tester) async {
    final h = buildVoice(captured: Uint8List(0));
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    final gesture = await holdMic(tester);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(sent, isEmpty);
    expect(h.calls, isEmpty, reason: 'silence is not worth a request');
    expect(find.textContaining('Nothing heard'), findsOneWidget);
  });

  testWidgets('picking an audio-chat mode reports it', (tester) async {
    final h = buildVoice();
    final modes = <ArchonVoiceMode>[];
    await pumpBar(
      tester,
      voice: h.voice,
      onTranscribed: (_) {},
      onModeChanged: modes.add,
    );

    await tester.tap(find.byTooltip(ArchonVoiceMode.voiceOnly.label));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(ArchonVoiceMode.talkAndText.label));
    await tester.pumpAndSettle();

    expect(modes, [ArchonVoiceMode.voiceOnly, ArchonVoiceMode.talkAndText]);
    expect(find.text(ArchonVoiceMode.talkAndText.hint), findsOneWidget);
  });

  testWidgets('a spoken reply can be cut short', (tester) async {
    final h = buildVoice();
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});

    // The caller starts playback; the bar learns about it from the stream.
    final speaking = h.voice.speak('Pull request opened.');
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Archon is speaking'), findsOneWidget);

    await tester.tap(find.byTooltip('Stop speaking'));
    await tester.pumpAndSettle();
    expect(h.play.stopped, isTrue);
    await speaking;
    await tester.pumpAndSettle();
  });

  testWidgets('the pulsing mic renders and is torn down on release', (
    tester,
  ) async {
    // The animated path ships to users, so it is built at least once here —
    // with bare pumps, since pumpAndSettle never returns under a live ticker.
    final h = buildVoice();
    final sent = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: ArchonVoiceBar(voice: h.voice, onTranscribed: sent.add),
          ),
        ),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(ArchonVoiceBar.micKey)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('Recording'), findsOneWidget);

    await gesture.up();
    await tester.pump();
    await tester.pump();
    // A surviving controller would fail the test with "a Ticker was active".
    expect(sent, ['ship it']);
  });

  testWidgets('the bar settles when the pulse is off', (tester) async {
    final h = buildVoice();
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});
    await holdMic(tester);
    // Would time out if the recording ring kept a repeating ticker alive.
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // Hands-free. Holding the mic through a back-and-forth is the thing this
  // replaces: one tap per turn, and Archon's reply arms the next take.
  Future<void> tapConversation(WidgetTester tester) async {
    await tester.tap(find.byKey(ArchonVoiceBar.conversationKey));
    await tester.pumpAndSettle();
  }

  Future<void> tapMic(WidgetTester tester) async {
    await tester.tap(find.byKey(ArchonVoiceBar.micKey));
    await tester.pumpAndSettle();
  }

  testWidgets('starting a conversation listens without holding', (
    tester,
  ) async {
    final h = buildVoice();
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});

    await tapConversation(tester);

    expect(h.rec.started, isTrue);
    expect(h.voice.state, ArchonVoiceState.recording);
    expect(find.textContaining('tap the mic to send'), findsOneWidget);
  });

  testWidgets('starting a conversation asks for spoken replies', (
    tester,
  ) async {
    final h = buildVoice();
    final modes = <ArchonVoiceMode>[];
    await pumpBar(
      tester,
      voice: h.voice,
      onTranscribed: (_) {},
      onModeChanged: modes.add,
    );

    await tapConversation(tester);

    // A conversation where only one side talks is not one.
    expect(modes, [ArchonVoiceMode.talkAndText]);
  });

  testWidgets('a tap sends the turn while conversing', (tester) async {
    final h = buildVoice(transcript: 'what is still running?');
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    await tapConversation(tester);
    await tapMic(tester);

    expect(sent, ['what is still running?']);
    expect(h.voice.state, ArchonVoiceState.idle);
  });

  testWidgets('the next turn arms itself when Archon stops speaking', (
    tester,
  ) async {
    final h = buildVoice();
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});
    await tapConversation(tester);
    await tapMic(tester);
    expect(h.voice.state, ArchonVoiceState.idle);
    h.rec.started = false;

    final speaking = h.voice.speak('Two agents are still running.');
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Archon is speaking'), findsOneWidget);

    await h.voice.stopSpeaking();
    await speaking;
    await tester.pumpAndSettle();

    expect(h.rec.started, isTrue, reason: 'the user should not have to ask');
    expect(h.voice.state, ArchonVoiceState.recording);
  });

  testWidgets('a reply does not arm a take once the conversation ends', (
    tester,
  ) async {
    final h = buildVoice();
    await pumpBar(tester, voice: h.voice, onTranscribed: (_) {});
    await tapConversation(tester);
    await tapMic(tester);
    await tapConversation(tester);
    h.rec.started = false;

    final speaking = h.voice.speak('Done.');
    await tester.pump();
    await tester.pump();
    await h.voice.stopSpeaking();
    await speaking;
    await tester.pumpAndSettle();

    expect(h.rec.started, isFalse);
  });

  testWidgets('ending a conversation discards the take in progress', (
    tester,
  ) async {
    final h = buildVoice();
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    await tapConversation(tester);
    expect(h.voice.state, ArchonVoiceState.recording);

    await tapConversation(tester);

    expect(h.rec.cancelled, isTrue);
    expect(sent, isEmpty);
    expect(h.voice.state, ArchonVoiceState.idle);
  });

  testWidgets('holding still works when no conversation is running', (
    tester,
  ) async {
    final h = buildVoice(transcript: 'push it');
    final sent = <String>[];
    await pumpBar(tester, voice: h.voice, onTranscribed: sent.add);

    final gesture = await holdMic(tester);
    await gesture.up();
    await tester.pumpAndSettle();

    expect(sent, ['push it']);
  });

  testWidgets('right-clicking the mic picks a microphone, not a take', (
    tester,
  ) async {
    final h = buildVoice();
    String? saved = 'sonar';
    await pumpBar(
      tester,
      voice: h.voice,
      onTranscribed: (_) {},
      readMic: () async => saved,
      saveMic: (id) async => saved = id,
    );

    await tester.tap(
      find.byKey(ArchonVoiceBar.micKey),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(h.rec.started, isFalse, reason: 'a right-click is not a take');
    expect(find.text('System default'), findsOneWidget);

    await tester.tap(find.text('Arctis Microphone'));
    await tester.pumpAndSettle();
    expect(saved, 'arctis');
    expect(find.text('Listening with Arctis Microphone.'), findsOneWidget);
    expect(h.rec.started, isFalse);
  });

  testWidgets('the system default can be picked back', (tester) async {
    final h = buildVoice();
    String? saved = 'arctis';
    await pumpBar(
      tester,
      voice: h.voice,
      onTranscribed: (_) {},
      readMic: () async => saved,
      saveMic: (id) async => saved = id,
    );

    await tester.tap(
      find.byKey(ArchonVoiceBar.micKey),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('System default'));
    await tester.pumpAndSettle();
    expect(saved, isNull);
  });

  testWidgets('right-clicking in a conversation does not start a take', (
    tester,
  ) async {
    final h = buildVoice();
    await pumpBar(
      tester,
      voice: h.voice,
      onTranscribed: (_) {},
      readMic: () async => null,
      saveMic: (_) async {},
    );
    await tester.tap(find.byKey(ArchonVoiceBar.conversationKey));
    await tester.pumpAndSettle();
    // Turning the conversation on arms a take; send it so the bar is idle.
    final gesture = await holdMic(tester);
    await gesture.up();
    await tester.pumpAndSettle();
    h.rec.started = false;

    await tester.tap(
      find.byKey(ArchonVoiceBar.micKey),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(find.text('System default'), findsOneWidget);
    expect(h.rec.started, isFalse);
  });
}
