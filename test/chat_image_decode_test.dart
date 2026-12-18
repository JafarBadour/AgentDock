// An agent that posts a photo used to cost its full decoded size: the bubble
// box is 320 px tall, but `Image.memory`/`Image.file` decoded at native
// resolution, so a 12 MP picture was ~48 MB resident and evicted every other
// row's bitmap from the image cache.
import 'dart:convert';
import 'dart:typed_data';

import 'package:agenthorde/app/app_theme.dart';
import 'package:agenthorde/features/agents/chat_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// A gradient, not noise: a real agent screenshot compresses, and the data
/// URI has to stay under [kMaxDataUriBytes] to reach the decode path at all.
Uint8List _png(int w, int h) {
  final im = img.Image(width: w, height: h);
  for (final p in im) {
    p
      ..r = (p.x * 255 ~/ w)
      ..g = (p.y * 255 ~/ h)
      ..b = 90;
  }
  return img.encodePng(im);
}

Widget _host(Widget child, {double devicePixelRatio = 3}) => ProviderScope(
  child: MaterialApp(
    theme: buildAppTheme(),
    home: MediaQuery(
      data: MediaQueryData(devicePixelRatio: devicePixelRatio),
      child: Scaffold(body: child),
    ),
  ),
);

void main() {
  testWidgets('a data-URI image decodes to the bubble box, not its own size',
      (tester) async {
    final src = 'data:image/png;base64,${base64Encode(_png(900, 600))}';
    await tester.pumpWidget(_host(ChatImage(src: src, alt: 'a chart')));
    await tester.pump();

    final image = tester.widget<Image>(find.byType(Image));
    final provider = image.image;
    expect(provider, isA<ResizeImage>());
    final resize = provider as ResizeImage;
    // 320 logical px at 3× — the decode budget, not the file's 600 px.
    expect(resize.height, (kChatImageMaxHeight * 3).round());
    expect(resize.width, isNull); // height-bound, aspect preserved
    expect(resize.policy, ResizeImagePolicy.fit);
    // A picture smaller than the box must not be blown up to fill it.
    expect(resize.allowUpscaling, isFalse);
    expect(resize.imageProvider, isA<MemoryImage>());
  });

  testWidgets('the decode budget follows the device pixel ratio',
      (tester) async {
    final src = 'data:image/png;base64,${base64Encode(_png(64, 64))}';
    await tester.pumpWidget(
      _host(ChatImage(src: src, alt: 'x'), devicePixelRatio: 1),
    );
    await tester.pump();
    final resize = tester.widget<Image>(find.byType(Image)).image
        as ResizeImage;
    expect(resize.height, kChatImageMaxHeight.round());
  });

  test('a data URI past the cap is refused before it is decoded', () {
    // The guard is on the declared length, so the bytes never materialize.
    final payload = 'A' * (kMaxDataUriBytes * 2);
    final refused = decodeDataUri('data:image/png;base64,$payload')!;
    expect(refused.bytes, isNull);
    expect(refused.declaredBytes, greaterThan(kMaxDataUriBytes));
  });
}
