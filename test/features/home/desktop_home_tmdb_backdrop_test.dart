// Windows: wide cards, the Continue cards and the Home banner take the TMDB
// backdrop before AniList / source landscape art, and Continue cards synced
// from another device (no episode still, no stored backdrop) find one on
// their own. Phone and TV are unchanged.
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_shortcut_catalog.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/metadata/tmdb_poster_service.dart';
import 'package:watch_app/core/models/home_section.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/ui/desktop_media_card.dart';
import 'package:watch_app/core/ui/desktop_tmdb_backdrop.dart';
import 'package:watch_app/core/ui/poster_card.dart';
import 'package:watch_app/features/home/desktop_home_page.dart';

const _aniListBanner =
    'https://s4.anilist.co/file/anilistcdn/media/anime/banner/16498.jpg';
const _cover =
    'https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/b16498.jpg';
const _cardBackdrop = 'https://image.tmdb.org/t/p/w780/wide.jpg';
const _bannerBackdrop = 'https://image.tmdb.org/t/p/w1280/wide.jpg';

/// Answers from a table; anything else is a 404. No real network.
class _Adapter implements HttpClientAdapter {
  _Adapter(this.routes);
  final Map<String, Object?> routes;
  int calls = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options, _, _) async {
    calls++;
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

MediaItem _anime({String? banner}) => MediaItem(
  id: 'mal:16498',
  title: 'Attack on Titan',
  url: 'zm://anime/mal:16498',
  type: ProviderType.anime,
  sourceId: 'zm',
  malId: 16498,
  cover: _cover,
  banner: banner,
);

/// A Continue entry synced from the phone: no still and no stored backdrop.
DesktopHomeResume _synced({String? backdrop, String? still}) =>
    DesktopHomeResume(
      title: 'Attack on Titan',
      subtitle: 'Episode 3',
      progress: .4,
      open: () {},
      image: _cover,
      headers: const {'Referer': 'x'},
      backdrop: backdrop,
      still: still,
      sourceId: 'allanime',
      showId: 'abc',
      malId: 16498,
    );

void main() {
  setUpAll(registerDefaultDesktopShortcuts);

  late ValueNotifier<bool> offline;

  /// Registers a backdrop service whose cache already knows [known] (keys
  /// as saved, values TMDB paths). It starts offline, so nothing is fetched
  /// until a test lets it.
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

  group('desktopTmdbBackdrop', () {
    test('Windows: a saved backdrop at the card or banner size', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      register({'bd:anime:mal:16498': '/wide.jpg'});
      expect(
        desktopTmdbBackdrop(_anime(), wideArt: _aniListBanner),
        _cardBackdrop,
      );
      expect(
        desktopTmdbBackdrop(_anime(), wideArt: _aniListBanner, banner: true),
        _bannerBackdrop,
      );
    });

    test('Windows: TMDB art and local files are kept as they are', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final service = register({'bd:anime:mal:16498': '/wide.jpg'});
      expect(
        desktopTmdbBackdrop(
          _anime(),
          wideArt: 'https://image.tmdb.org/t/p/original/own.jpg',
        ),
        isNull,
      );
      expect(
        desktopTmdbBackdrop(_anime(), wideArt: 'file:///C:/show/banner.jpg'),
        isNull,
      );
      expect(service.waiting, 0);
    });

    test('Windows: nothing known yet queues a lookup', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final service = register({});
      expect(desktopTmdbBackdrop(_anime(), wideArt: _aniListBanner), isNull);
      expect(service.waiting, 1);
    });

    test('Android unchanged: never a TMDB backdrop', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final service = register({'bd:anime:mal:16498': '/wide.jpg'});
      expect(desktopTmdbBackdrop(_anime(), wideArt: _aniListBanner), isNull);
      expect(service.waiting, 0);
    });
  });

  group('wide poster cards', () {
    test('Windows: the TMDB backdrop before the AniList banner', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      register({
        'bd:anime:mal:16498': '/wide.jpg',
        'anime:mal:16498': '/tall.jpg',
      });
      final wide = desktopShapedArtChoice(
        _anime(banner: _aniListBanner),
        wide: true,
        chosen: _cover,
      );
      expect(wide.url, _cardBackdrop);
      // Shown when the TMDB file fails to load.
      expect(wide.fallback, _aniListBanner);
      // A poster card of the same title keeps its own pin (the TMDB poster).
      final tall = desktopShapedArtChoice(
        _anime(banner: _aniListBanner),
        wide: false,
        chosen: _cover,
      );
      expect(tall.url, 'https://image.tmdb.org/t/p/w342/tall.jpg');
    });

    test('Windows: no backdrop known keeps the landscape art', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      register({});
      final wide = desktopShapedArtChoice(
        _anime(banner: _aniListBanner),
        wide: true,
        chosen: _cover,
      );
      expect(wide.url, _aniListBanner);
      expect(wide.fallback, isNull);
    });

    test('Android unchanged: the landscape art', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      register({'bd:anime:mal:16498': '/wide.jpg'});
      expect(
        desktopShapedArtChoice(
          _anime(banner: _aniListBanner),
          wide: true,
          chosen: _cover,
        ).url,
        _aniListBanner,
      );
    });
  });

  group('Continue cards', () {
    test('the lookup title comes from the show url or the MAL id', () {
      final anime = desktopResumeLookupItem(_synced())!;
      expect(anime.type, ProviderType.anime);
      expect(anime.malId, 16498);
      expect(TmdbPosterService.keyFor(anime), 'anime:mal:16498');

      final movie = desktopResumeLookupItem(
        DesktopHomeResume(
          title: 'The Odyssey',
          subtitle: '',
          progress: 0,
          open: () {},
          sourceId: 'zm',
          showId: 'zm://movie/tmdb:1',
        ),
      )!;
      expect(TmdbPosterService.keyFor(movie), 'movie:1');

      final show = desktopResumeLookupItem(
        DesktopHomeResume(
          title: 'Severance',
          subtitle: '',
          progress: 0,
          open: () {},
          sourceId: 'zm',
          showId: 'x',
          showUrl: 'zm://tv/tmdb:95396',
        ),
      )!;
      expect(TmdbPosterService.keyFor(show), 'tv:95396');

      expect(
        desktopResumeLookupItem(
          DesktopHomeResume(
            title: 'No ids',
            subtitle: '',
            progress: 0,
            open: () {},
            sourceId: 'src',
            showId: 'abc',
          ),
        ),
        isNull,
      );
    });

    test('an entry without ids borrows them from a known catalogue twin', () {
      // Watched on the phone through a plain source: no MAL id, no zm url.
      final plain = DesktopHomeResume(
        title: 'Attack on Titan',
        subtitle: '',
        progress: 0,
        open: () {},
        sourceId: 'aniyomi:1',
        showId: '/anime/aot',
      );
      expect(desktopResumeLookupItem(plain), isNull);
      final twin = desktopResumeLookupFor(plain, [_anime()])!;
      expect(TmdbPosterService.keyFor(twin), 'anime:mal:16498');
      // No catalogue title of that name: still nothing.
      expect(desktopResumeLookupFor(plain, const []), isNull);
      // Two different shows with that name: no guess.
      final film = MediaItem(
        id: 'zm://movie/tmdb:7',
        title: 'Attack on Titan',
        url: 'zm://movie/tmdb:7',
        type: ProviderType.movie,
        sourceId: 'zm',
        tmdbId: 7,
      );
      expect(desktopResumeLookupFor(plain, [_anime(), film]), isNull);
      // The same source and show id always wins.
      final same = MediaItem(
        id: '/anime/aot',
        title: 'Shingeki',
        url: '/anime/aot',
        type: ProviderType.anime,
        sourceId: 'aniyomi:1',
        anilistId: 16498,
      );
      expect(
        TmdbPosterService.keyFor(
          desktopResumeLookupFor(plain, [_anime(), film, same])!,
        ),
        'anime:al:16498',
      );
    });

    test('Windows: a twin gives a plain synced entry its backdrop', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      register({'bd:anime:mal:16498': '/wide.jpg'});
      final plain = DesktopHomeResume(
        title: 'Attack on Titan',
        subtitle: '',
        progress: 0,
        open: () {},
        image: _cover,
        sourceId: 'aniyomi:1',
        showId: '/anime/aot',
      );
      expect(desktopResumeArtwork(plain, [_anime()]).url, _cardBackdrop);
    });

    test('Windows: still, then TMDB backdrop, then stored, then poster', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      register({'bd:anime:mal:16498': '/wide.jpg'});
      expect(desktopResumeArtwork(_synced(still: 's'), const []).url, 's');
      final tmdb = desktopResumeArtwork(
        _synced(backdrop: _aniListBanner),
        const [],
      );
      expect(tmdb.url, _cardBackdrop);
      expect(tmdb.headers, isNull);
      // A stored backdrop already from TMDB is kept.
      const stored = 'https://image.tmdb.org/t/p/w1280/stored.jpg';
      expect(
        desktopResumeArtwork(_synced(backdrop: stored), const []).url,
        stored,
      );
      // A synced card with nothing stored still gets the backdrop.
      expect(desktopResumeArtwork(_synced(), const []).url, _cardBackdrop);
    });

    test('Windows: no backdrop known keeps the poster and its headers', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      final service = register({});
      final art = desktopResumeArtwork(_synced(), const []);
      expect(art.url, _cover);
      expect(art.headers, {'Referer': 'x'});
      expect(service.waiting, 1);
    });
  });

  Widget home({
    List<MediaItem> featured = const [],
    List<DesktopHomeResume> resume = const [],
  }) => MaterialApp(
    home: MediaQuery(
      data: const MediaQueryData(size: Size(1366, 900)),
      child: Scaffold(
        body: DesktopHomePage(
          featured: featured,
          sections: [HomeSection(title: 'Trending', items: featured)],
          resume: resume,
          releases: const [],
          downloads: const [],
          offline: false,
          reading: false,
          meta: (_) async => null,
          onPlay: (_) {},
          onOpen: (_) {},
          onMenu: (_) {},
          onSection: (_) {},
          onHistory: () {},
          onReleases: () {},
          onRefresh: () async {},
          playLabel: (_) => 'Watch now',
        ),
      ),
    ),
  );

  testWidgets(
    'Windows: a synced Continue card takes the backdrop once it is found',
    (tester) async {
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
      await tester.pumpWidget(home(resume: [_synced()]));
      await tester.pump();
      DesktopMediaArtwork card() => tester.widget<DesktopMediaArtwork>(
        find.descendant(
          of: find.byKey(const ValueKey('desktop-home-resume-0')),
          matching: find.byType(DesktopMediaArtwork),
        ),
      );
      // Nothing known yet: the poster, shown whole over its fill.
      expect(card().url, _cover);
      // The network comes back and the lookup finishes.
      offline.value = false;
      for (
        var i = 0;
        i < 50 && service.cachedBackdropPath(_anime()) == null;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(service.cachedBackdropPath(_anime()), '/wide.jpg');
      await tester.pump();
      expect(card().url, _cardBackdrop);
      expect(card().headers, isNull);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('Windows: the banner takes the w1280 TMDB backdrop', (
    tester,
  ) async {
    register({'bd:anime:mal:16498': '/wide.jpg'});
    await tester.pumpWidget(home(featured: [_anime(banner: _aniListBanner)]));
    await tester.pump();
    final art = tester.widget<DesktopMediaArtwork>(
      find.byKey(const ValueKey('desktop-home-feature-art')),
    );
    expect(art.url, _bannerBackdrop);
    expect(art.headers, isNull);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'Windows: the banner keeps the AniList banner while TMDB is unknown',
    (tester) async {
      final service = register({});
      await tester.pumpWidget(home(featured: [_anime(banner: _aniListBanner)]));
      await tester.pump();
      final art = tester.widget<DesktopMediaArtwork>(
        find.byKey(const ValueKey('desktop-home-feature-art')),
      );
      expect(art.url, _aniListBanner);
      // Its lookup is already queued.
      expect(service.waiting, greaterThanOrEqualTo(1));
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
