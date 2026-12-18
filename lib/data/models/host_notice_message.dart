/// A transcript row the *host* wrote about the agent — e.g. "no activity for
/// 15 min, still running". Stored with role `system` like a thought, but
/// marked so the UI shows it as a notice instead of folding it into the
/// agent's thinking. Mirrors `protocol.NOTICE_MARKER` in ADSM.
class HostNoticeMessage {
  static const marker = '<!--agentdock-notice-->';

  static String encode(String text) => '$marker\n${text.trim()}';

  static bool isNotice(String content) => content.trimLeft().startsWith(marker);

  /// Strip the marker for display; anything else passes through untouched.
  static String display(String content) {
    final t = content.trimLeft();
    if (t.startsWith(marker)) return t.substring(marker.length).trim();
    return content;
  }
}
