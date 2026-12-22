/// What a dictation has said so far, across recogniser sessions.
///
/// Android's recogniser ends a session on its own — eight seconds of silence,
/// its own two-minute cap, or an internal limit partway through a long
/// paragraph — and every session reports `recognizedWords` from *its* start.
/// Treating that string as the whole transcript meant a long paragraph
/// "stopped at some point": the first session's words were overwritten by
/// the second's, or the hold went on with nothing arriving at all. So:
/// finished sessions are committed here and the live session's partial sits
/// on top, and [text] is always the two joined.
class DictationTranscript {
  final List<String> _committed = [];
  String _current = '';

  /// Words the recogniser has finalised, in order.
  List<String> get committed => List.unmodifiable(_committed);

  /// The live session's latest partial.
  String get current => _current;

  /// Everything heard so far, as one string.
  String get text {
    final parts = [..._committed, if (_current.trim().isNotEmpty) _current];
    return parts.map((p) => p.trim()).where((p) => p.isNotEmpty).join(' ');
  }

  bool get isEmpty => text.isEmpty;

  /// A partial result for the live session: it replaces the previous partial
  /// of the same session, never the committed text.
  void onPartial(String words) {
    _current = words;
  }

  /// The recogniser finalised the live session's words.
  void onFinal(String words) {
    _current = words;
    _commitCurrent();
  }

  /// The session ended (`done` / `notListening`) without a final result —
  /// keep whatever the last partial said rather than lose it.
  void onSessionEnded() => _commitCurrent();

  void clear() {
    _committed.clear();
    _current = '';
  }

  void _commitCurrent() {
    final t = _current.trim();
    if (t.isNotEmpty) _committed.add(t);
    _current = '';
  }
}
