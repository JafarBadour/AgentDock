import 'package:agentplantation/services/gcp_speech_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('tailForPreview', () {
    test('short dictation is shown whole', () {
      expect(GcpSpeechService.tailForPreview('  hello there  '), 'hello there');
    });

    test('long dictation shows its tail, cut on a word', () {
      final words = List.generate(60, (i) => 'word$i').join(' ');
      final tail = GcpSpeechService.tailForPreview(words, maxChars: 40);
      expect(tail.startsWith('…'), isTrue);
      expect(tail.length, lessThanOrEqualTo(41));
      expect(tail.endsWith('word59'), isTrue);
      // Never starts mid-word.
      expect(tail.substring(1).startsWith('word'), isTrue);
    });

    test('one unbroken token is cut by characters', () {
      final tail = GcpSpeechService.tailForPreview('a' * 200, maxChars: 50);
      expect(tail, '…${'a' * 50}');
    });

    test('empty stays empty', () {
      expect(GcpSpeechService.tailForPreview(''), '');
    });
  });
}
