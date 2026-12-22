import 'package:agenthorde/services/dictation_transcript.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // Android's recogniser ends a session on its own partway through a long
  // paragraph and reports the next session's words from its own start. The
  // transcript used to be whatever the latest session said, so the first
  // half of the paragraph vanished — "it stops at some point".
  test('a new session appends to the committed text instead of replacing it',
      () {
    final t = DictationTranscript();
    t.onPartial('the first');
    t.onPartial('the first half of');
    t.onFinal('the first half of the paragraph');
    t.onPartial('and then');
    t.onPartial('and then the rest');
    expect(t.text, 'the first half of the paragraph and then the rest');
  });

  test('a partial replaces only the live session', () {
    final t = DictationTranscript();
    t.onFinal('one');
    t.onPartial('tw');
    t.onPartial('two');
    expect(t.text, 'one two');
    expect(t.committed, ['one']);
  });

  test('a session that ends without a final result keeps its last partial',
      () {
    final t = DictationTranscript();
    t.onPartial('heard but never finalised');
    t.onSessionEnded();
    expect(t.committed, ['heard but never finalised']);
    expect(t.current, isEmpty);
  });

  test('empty and whitespace sessions leave no trace', () {
    final t = DictationTranscript();
    t.onFinal('   ');
    t.onSessionEnded();
    t.onFinal('words');
    t.onPartial('');
    expect(t.text, 'words');
    expect(t.committed, ['words']);
  });

  test('clear forgets everything', () {
    final t = DictationTranscript();
    t.onFinal('a');
    t.onPartial('b');
    t.clear();
    expect(t.isEmpty, isTrue);
  });
}
