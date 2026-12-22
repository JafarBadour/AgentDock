/// What the user typed, turned into something a web view can load.
///
/// `example.com` must work — demanding a scheme in a phone URL bar is a tax
/// nobody pays anywhere else. Anything that is not address-shaped (a space,
/// or no dot at all) is a search, not a typo to fail on.
String? normalizeBrowserUrl(String input) {
  final text = input.trim();
  if (text.isEmpty) return null;

  final scheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://').firstMatch(text);
  if (scheme != null) return text;
  if (text.startsWith('about:') || text.startsWith('data:')) return text;

  final looksLikeHost = !text.contains(' ') &&
      text.contains('.') &&
      !text.startsWith('.') &&
      !text.endsWith('.');
  if (looksLikeHost) return 'https://$text';

  return 'https://duckduckgo.com/?q=${Uri.encodeQueryComponent(text)}';
}

/// `news.ycombinator.com` — the part of a URL worth showing in a list row.
String browserUrlLabel(String url) {
  if (url.isEmpty) return '';
  final host = Uri.tryParse(url)?.host ?? '';
  return host.isEmpty ? url : host;
}
