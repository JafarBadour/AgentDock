// Image markers reach the device from the host — an imported outbound queue
// entry or a pulled transcript — and `p.join(docs.path, relativePath)` with no
// containment check would read whatever the marker named and base64 it into
// the next session/prompt.
import 'package:agenthorde/data/models/prompt_image.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a marker that escapes chat_images is rejected', () {
    for (final bad in const [
      '../secrets/ssh_private_key',
      'chat_images/../../Library/secrets/ssh_private_key',
      'chat_images/c1/../../../etc/passwd',
      '/etc/passwd',
      'C:/Windows/win.ini',
      r'chat_images\..\..\secrets\key',
      'secrets/key.png',
      'chat_images',
      '',
    ]) {
      expect(
        ChatImageCodec.isSafeRelativePath(bad),
        isFalse,
        reason: 'must reject $bad',
      );
      expect(ChatImageCodec.resolveSafe('/docs', bad), isNull);
    }
  });

  test('a normal stored image is accepted', () {
    const good = 'chat_images/chat-1/abc.png';
    expect(ChatImageCodec.isSafeRelativePath(good), isTrue);
    expect(ChatImageCodec.resolveSafe('/docs', good), '/docs/$good');
  });

  test('listRefs drops an escaping marker but keeps the rest', () {
    const content =
        '<!--agentdock-img:../../secrets/key|image/png-->\n'
        '<!--agentdock-img:chat_images/c1/ok.png|image/png-->\n'
        'look at this';

    final refs = ChatImageCodec.listRefs(content);

    expect(refs.map((r) => r.relativePath), ['chat_images/c1/ok.png']);
    // The text still reads cleanly either way.
    expect(ChatImageCodec.displayText(content), 'look at this');
  });
}
