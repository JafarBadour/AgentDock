// What the user types, and what actually gets loaded.
import 'package:agenthorde/features/browser/browser_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a bare host gets https, not a failure', () {
    expect(normalizeBrowserUrl('example.com'), 'https://example.com');
    expect(
      normalizeBrowserUrl('news.ycombinator.com/newest'),
      'https://news.ycombinator.com/newest',
    );
  });

  test('an explicit scheme is left exactly as typed', () {
    expect(normalizeBrowserUrl('http://box.local:8080/'),
        'http://box.local:8080/');
    expect(normalizeBrowserUrl('about:blank'), 'about:blank');
  });

  test('words are a search, not an address', () {
    final url = normalizeBrowserUrl('flutter proxy override')!;
    expect(url, startsWith('https://duckduckgo.com/?q='));
    expect(url, contains('flutter+proxy+override'));
  });

  test('nothing typed loads nothing', () {
    expect(normalizeBrowserUrl('   '), isNull);
  });

  test('the row label is the hostname', () {
    expect(browserUrlLabel('https://news.ycombinator.com/item?id=1'),
        'news.ycombinator.com');
    expect(browserUrlLabel(''), '');
  });
}
