import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/tv/tv_fade_in_art.dart';

/// An image that loads, or fails, only when the test says so.
class _ManualImage extends ImageProvider<_ManualImage> {
  final result = Completer<ImageInfo>();

  @override
  Future<_ManualImage> obtainKey(ImageConfiguration configuration) =>
      Future.value(this);

  @override
  ImageStreamCompleter loadImage(_ManualImage key, ImageDecoderCallback _) =>
      OneFrameImageStreamCompleter(result.future);
}

void main() {
  late ui.Image pixel;
  setUp(() async => pixel = await createTestImage(width: 2, height: 2));

  Future<void> show(
    WidgetTester tester,
    ImageProvider? art,
    ImageProvider cover,
  ) => tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: TvFadeInArt(art: art, cover: cover, width: 100, height: 60),
    ),
  );

  Finder imageOf(ImageProvider provider) =>
      find.byWidgetPredicate((w) => w is Image && w.image == provider);

  double artOpacity(WidgetTester tester) =>
      tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;

  testWidgets('the cover fills in until the art has loaded', (tester) async {
    final art = _ManualImage();
    final cover = _ManualImage();
    await show(tester, art, cover);
    await tester.pump(const Duration(seconds: 5));
    expect(imageOf(cover), findsOneWidget);
    expect(artOpacity(tester), 0);

    art.result.complete(ImageInfo(image: pixel));
    await tester.pumpAndSettle();
    expect(artOpacity(tester), 1);
    expect(imageOf(cover), findsNothing);
  });

  testWidgets('a better picture replaces the first without a gap', (
    tester,
  ) async {
    final first = _ManualImage();
    final better = _ManualImage();
    final cover = _ManualImage();
    await show(tester, first, cover);
    first.result.complete(ImageInfo(image: pixel));
    await tester.pumpAndSettle();

    await show(tester, better, cover);
    await tester.pump(const Duration(seconds: 1));
    expect(artOpacity(tester), 1);
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNotNull);
  });

  testWidgets('the cover stays when the art fails', (tester) async {
    final art = _ManualImage();
    final cover = _ManualImage();
    await show(tester, art, cover);
    art.result.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(imageOf(cover), findsOneWidget);
  });
}
