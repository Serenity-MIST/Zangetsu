// Windows landscape cards: a card still on the portrait poster is never
// pinned to it, and takes the TMDB backdrop once the lookup finds one.
// Titles TMDB cannot map keep the poster over its blurred fill. Phone and TV
// are unchanged.
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/metadata/tmdb_poster_service.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/ui/desktop_media_card.dart';
import 'package:watch_app/core/ui/poster_card.dart';

const _cover =
    'https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/b16498.jpg';
const _banner =
    'https://s4.anilist.co/file/anilistcdn/media/anime/banner/16498.jpg';
const _cardBackdrop = 'https://image.tmdb.org/t/p/w780/wide.jpg';

/// Answers from a table; anything else is a 404. No real network.
class _Adapter implements HttpClientAdapter {
  _Adapter(this.routes);
  final Map<String, Object?> routes;

  @override
  Future<ResponseBody> fetch(RequestOptions options, _, _) async {
    final route = routes['${options.uri.host}${options.uri.path}'];
    return ResponseBody.fromString(
      route == null ? '{}' : jsonEncode(route),
      route == null ? 404 : 200,
      headers: const {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// An anime TMDB can map by its MyAnimeList id.
MediaItem _anime({
  String? banner,
  bool adult = false,
  Map<String, String>? headers,
  int? malId = 16498,
  String sourceId = 'zm',
}) => MediaItem(
  id: 'show',
  title: 'Attack on Titan',
  url: malId == null ? 'https://example.com/show' : 'zm://anime/mal:$malId',
  type: ProviderType.anime,
  sourceId: sourceId,
  malId: malId,
  cover: _cover,
  coverHeaders: headers,
  banner: banner,
  isAdult: adult,
);

void main() {
  late ValueNotifier<bool> offline;

  /// Registers a backdrop service knowing [known]; it starts offline.
  TmdbPosterService register(
    Map<String, String> known, {
    Map<String, Object?> routes = const {},
  }) {
    offline = ValueNotifier(true);
    final today = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 86400000;
    final service = TmdbPosterService(
      Dio()..httpClientAdapter = _Adapter(routes),
      store: MemoryTmdbPosterStore({
        for (final MapEntry(:key, :value) in known.entries)
          key: jsonEncode({'p': value, 'd': today}),
      }),
      offline: offline,
      gap: Duration.zero,
    );
    if (sl.isRegistered<TmdbPosterService>()) {
      sl.unregister<TmdbPosterService>();
    }
    sl.registerSingleton<TmdbPosterService>(service);
    return service;
  }

  setUp(DesktopArtPins.clear);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    DesktopArtPins.clear();
    if (sl.isRegistered<TmdbPosterService>()) {
      sl.unregister<TmdbPosterService>();
    }
  });

  test('Windows: a wide card on its poster is not pinned to it', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final service = register({});
    final first = desktopShapedArtChoice(_anime(), wide: true, chosen: _cover);
    expect(first.url, _cover);
    expect(first.fallback, isNull);
    expect(DesktopArtPins.length, 0);
    // Its lookup is queued at once.
    expect(service.waiting, 1);
    // The backdrop becomes known (a later session or a finished lookup).
    register({'bd:anime:mal:16498': '/wide.jpg'});
    final next = desktopShapedArtChoice(_anime(), wide: true, chosen: _cover);
    expect(next.url, _cardBackdrop);
    expect(next.fallback, _cover);
    // Now that it is known, it is pinned.
    expect(DesktopArtPins.length, 1);
  });

  test('Windows: portrait cards keep pinning their first picture', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    register({});
    desktopShapedArtChoice(_anime(), wide: false, chosen: _cover);
    expect(DesktopArtPins.length, 1);
  });

  test('Windows: which wide cards wait for a backdrop', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    register({});
    expect(desktopWideArtAwaitsBackdrop(_anime(), shownUrl: _cover), isTrue);
    expect(desktopShelfCardAwaitsBackdrop(_anime(), wide: true), isTrue);
    // Portrait cards never wait.
    expect(desktopShelfCardAwaitsBackdrop(_anime(), wide: false), isFalse);
    // Already on wide art: never swapped.
    expect(
      desktopWideArtAwaitsBackdrop(_anime(banner: _banner), shownUrl: _banner),
      isFalse,
    );
    // Titles TMDB cannot map keep the beta 2 portrait-over-blur look.
    expect(
      desktopWideArtAwaitsBackdrop(_anime(adult: true), shownUrl: _cover),
      isFalse,
    );
    expect(
      desktopWideArtAwaitsBackdrop(
        _anime(headers: const {'x-ani-src': '1'}),
        shownUrl: _cover,
      ),
      isFalse,
    );
    expect(
      desktopWideArtAwaitsBackdrop(
        _anime(headers: const {'x-mihon-src': '1'}),
        shownUrl: _cover,
      ),
      isFalse,
    );
    expect(
      desktopWideArtAwaitsBackdrop(_anime(malId: null), shownUrl: _cover),
      isFalse,
    );
    expect(
      desktopWideArtAwaitsBackdrop(
        _anime(sourceId: 'stremio'),
        shownUrl: _cover,
      ),
      isFalse,
    );
    // A known backdrop: nothing to wait for.
    register({'bd:anime:mal:16498': '/wide.jpg'});
    expect(desktopWideArtAwaitsBackdrop(_anime(), shownUrl: _cover), isFalse);
  });

  test('Android unchanged: no card ever waits', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    register({});
    expect(desktopWideArtAwaitsBackdrop(_anime(), shownUrl: _cover), isFalse);
    expect(desktopShelfCardAwaitsBackdrop(_anime(), wide: true), isFalse);
  });

  testWidgets('Windows: a waiting card rebuilds once its backdrop is found', (
    tester,
  ) async {
    final service = register(
      {},
      routes: {
        'api.ani.zip/mappings': {
          'titles': {'en': 'Attack on Titan'},
          'episodes': {
            '1': {'episode': '1', 'seasonNumber': 1, 'airdate': '2013-04-07'},
          },
          'mappings': {'type': 'TV', 'themoviedb_id': '1429'},
        },
        'api.themoviedb.org/3/tv/1429': {'name': 'Attack on Titan'},
        'api.themoviedb.org/3/tv/1429/images': {
          'backdrops': [
            {'file_path': '/wide.jpg', 'iso_639_1': null, 'vote_average': 6},
          ],
        },
      },
    );
    final item = _anime();
    var builds = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: DesktopBackdropWatch(
          item: item,
          waiting: desktopShelfCardAwaitsBackdrop(item, wide: true),
          builder: (_) {
            builds++;
            return Text(
              desktopShapedArtChoice(item, wide: true, chosen: _cover).url!,
            );
          },
        ),
      ),
    );
    expect(find.text(_cover), findsOneWidget);
    offline.value = false;
    for (var i = 0; i < 50 && service.cachedBackdropPath(item) == null; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(service.cachedBackdropPath(item), '/wide.jpg');
    await tester.pump();
    expect(find.text(_cardBackdrop), findsOneWidget);
    final after = builds;
    // Later finds never rebuild it again.
    await tester.pump(const Duration(milliseconds: 50));
    expect(builds, after);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Windows: a card already on wide art does not listen', (
    tester,
  ) async {
    register({});
    final item = _anime(banner: _banner);
    var builds = 0;
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: DesktopBackdropWatch(
          item: item,
          waiting: desktopShelfCardAwaitsBackdrop(item, wide: true),
          builder: (_) {
            builds++;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(builds, 1);
    expect(desktopShelfCardAwaitsBackdrop(item, wide: true), isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
