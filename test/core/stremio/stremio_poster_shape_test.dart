import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/stremio/stremio_poster_shape.dart';
import 'package:watch_app/core/ui/poster_card.dart';

MediaItem item(String? shape, {String source = 'stremio'}) => MediaItem(
  id: 'a',
  title: 'Title',
  url: 'stremio://a',
  sourceId: source,
  type: ProviderType.movie,
  posterShape: shape,
);

void main() {
  setUp(() => sl.registerSingleton<AppMode>(const AppMode(isTv: false)));
  tearDown(() => sl.unregister<AppMode>());

  test('landscape artwork uses addon art before backdrop and poster', () {
    const media = MediaItem(
      id: 'a',
      title: 'A',
      url: 'stremio://a',
      sourceId: 'stremio',
      type: ProviderType.movie,
      cover: 'poster',
      banner: 'backdrop',
      landscapePoster: 'landscape',
    );
    expect(stremioPosterImage(media, landscape: true), 'landscape');
    expect(stremioPosterImage(media, landscape: false), 'poster');
    expect(stremioPosterImage(item(null), landscape: true), isNull);
    expect(stremioPosterAspect(item('square'), landscape: true), 16 / 9);
    expect(media.copyWith().landscapePoster, 'landscape');
    expect(media.toJson().containsKey('landscapePoster'), isFalse);
    const backdrop = MediaItem(
      id: 'b',
      title: 'B',
      url: '',
      sourceId: 'stremio',
      type: ProviderType.movie,
      cover: 'poster',
      banner: 'backdrop',
    );
    expect(stremioPosterImage(backdrop, landscape: true), 'backdrop');
    const poster = MediaItem(
      id: 'c',
      title: 'C',
      url: '',
      sourceId: 'stremio',
      type: ProviderType.movie,
      cover: 'poster',
      banner: '  ',
    );
    expect(stremioPosterImage(poster, landscape: true), 'poster');
  });
  test('declared artwork ratios preserve card geometry', () {
    expect(
      posterCellHeight(160, artAspectRatio: 16 / 9, titleInside: true),
      90,
    );
    expect(posterCellHeight(160, artAspectRatio: 1, titleInside: true), 160);
    expect(
      posterCellHeight(160, artAspectRatio: 2 / 3, titleInside: true),
      240,
    );
  });

  testWidgets(
    'landscape shaped addon cards keep the supplied poster outside landscape mode',
    (tester) async {
      const media = MediaItem(
        id: 'a',
        title: 'A',
        url: '',
        sourceId: 'stremio',
        type: ProviderType.movie,
        cover: 'https://img.example/poster',
        banner: 'https://img.example/backdrop',
        landscapePoster: 'https://img.example/wide',
      );
      await tester.pumpWidget(
        const MaterialApp(
          home: SizedBox(
            width: 184,
            height: 150,
            child: PosterCard(title: 'A', logoItem: media, wideOverride: true),
          ),
        ),
      );
      expect(
        tester
            .widget<CachedNetworkImage>(find.byType(CachedNetworkImage))
            .imageUrl,
        'https://img.example/poster',
      );
    },
  );
  testWidgets(
    'addon shape uses its poster rather than replacing it with backdrop',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 184,
              height: 150,
              child: PosterCard(
                title: 'Title',
                imageUrl: 'https://img.example/poster.jpg',
                wideImageUrl: 'https://img.example/background.jpg',
                wideOverride: true,
              ),
            ),
          ),
        ),
      );
      expect(
        tester
            .widget<CachedNetworkImage>(find.byType(CachedNetworkImage))
            .imageUrl,
        'https://img.example/poster.jpg',
      );
    },
  );
  test('only known Stremio poster shapes override the existing layout', () {
    expect(stremioPosterAspect(item('landscape')), 16 / 9);
    expect(stremioPosterAspect(item('square')), 1);
    expect(stremioPosterAspect(item('poster')), 2 / 3);
    expect(stremioPosterAspect(item(' LANDSCAPE ')), 16 / 9);
    for (final shape in [null, '', 'unknown']) {
      expect(stremioPosterAspect(item(shape)), isNull);
    }
    expect(
      stremioPosterAspect(item('landscape', source: 'cs:Example')),
      isNull,
    );
  });
}
