// Windows: TMDB backdrops (wide pictures) from the same service, id matching
// and cache as the TMDB posters.
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/metadata/tmdb_poster_service.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';

/// Answers TMDB and AniZip calls from a table, with no network.
class _Adapter implements HttpClientAdapter {
  _Adapter(this.routes);
  final Map<String, Object?> routes;
  final requests = <Uri>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, _, _) async {
    requests.add(options.uri);
    final route = routes['${options.uri.host}${options.uri.path}'];
    if (route == null) {
      return ResponseBody.fromString('{"status_code":34}', 404, headers: _json);
    }
    return ResponseBody.fromString(jsonEncode(route), 200, headers: _json);
  }

  /// Calls whose path contains [part].
  int count(String part) =>
      requests.where((u) => '${u.host}${u.path}'.contains(part)).length;

  @override
  void close({bool force = false}) {}
}

const _json = {
  'content-type': ['application/json'],
};
const _tmdb = 'api.themoviedb.org/3';
const _aniZip = 'api.ani.zip/mappings';

/// An AniZip payload for TMDB show 1429 at [season].
Map<String, Object?> _payload({
  int season = 1,
  String airdate = '2013-04-07',
}) => {
  'titles': {'en': 'Attack on Titan'},
  'episodes': {
    '1': {'episode': '1', 'seasonNumber': season, 'airdate': airdate},
  },
  'mappings': {'type': 'TV', 'themoviedb_id': '1429', 'mal_id': 16498},
};

/// A TMDB images answer with these backdrops and posters.
Map<String, Object?> _images({
  List<(String, String?, num)> backdrops = const [],
  List<(String, String?, num)> posters = const [],
}) => {
  'backdrops': [
    for (final (path, lang, vote) in backdrops)
      {'file_path': path, 'iso_639_1': lang, 'vote_average': vote},
  ],
  'posters': [
    for (final (path, lang, vote) in posters)
      {'file_path': path, 'iso_639_1': lang, 'vote_average': vote},
  ],
};

MediaItem _anime({int malId = 16498}) => MediaItem(
  id: 'mal:$malId',
  title: 'Shingeki no Kyojin',
  englishTitle: 'Attack on Titan',
  url: 'zm://anime/mal:$malId',
  type: ProviderType.anime,
  sourceId: 'zm',
  malId: malId,
);

void main() {
  late _Adapter adapter;
  late MemoryTmdbPosterStore store;

  TmdbPosterService service() => TmdbPosterService(
    Dio()..httpClientAdapter = adapter,
    store: store,
    gap: Duration.zero,
  );

  setUp(() => store = MemoryTmdbPosterStore());

  group('pickBackdrop', () {
    test('textless first, then English, never another language', () {
      expect(
        TmdbPosterService.pickBackdrop(
          _images(
            backdrops: [
              ('/en.jpg', 'en', 9),
              ('/none.jpg', null, 5),
              ('/ja.jpg', 'ja', 10),
            ],
          ),
        ),
        '/none.jpg',
      );
      expect(
        TmdbPosterService.pickBackdrop(
          _images(backdrops: [('/en.jpg', 'en', 2), ('/ja.jpg', 'ja', 10)]),
        ),
        '/en.jpg',
      );
      expect(
        TmdbPosterService.pickBackdrop(
          _images(backdrops: [('/ja.jpg', 'ja', 10)]),
        ),
        isNull,
      );
      expect(TmdbPosterService.pickBackdrop(null), isNull);
    });

    test('the best rated textless backdrop wins', () {
      expect(
        TmdbPosterService.pickBackdrop(
          _images(backdrops: [('/a.jpg', null, 4), ('/b.jpg', 'xx', 7)]),
        ),
        '/b.jpg',
      );
    });
  });

  test(
    'a first season: backdrop found, poster saved from the same answer',
    () async {
      adapter = _Adapter({
        _aniZip: _payload(),
        '$_tmdb/tv/1429': {
          'name': 'Attack on Titan',
          'first_air_date': '2013-04-07',
        },
        '$_tmdb/tv/1429/images': _images(
          backdrops: [('/wide.jpg', null, 6)],
          posters: [('/tall.jpg', 'en', 6)],
        ),
      });
      final s = service();
      var found = 0;
      s.backdropsFound.addListener(() => found++);
      expect(s.backdropPathFor(_anime()), isNull);
      await s.idle();
      expect(s.cachedBackdropPath(_anime()), '/wide.jpg');
      expect(found, 1);
      // The poster came with the same images answer: no second lookup.
      expect(s.cachedPosterPath(_anime()), '/tall.jpg');
      s.request(_anime());
      await s.idle();
      expect(adapter.count('/images'), 1);
      // Saved under its own key, apart from the poster.
      expect(
        jsonDecode(store.entries['bd:anime:mal:16498']!)['p'],
        '/wide.jpg',
      );
      expect(jsonDecode(store.entries['anime:mal:16498']!)['p'], '/tall.jpg');
    },
  );

  test('a poster lookup also saves the backdrop', () async {
    adapter = _Adapter({
      _aniZip: _payload(),
      '$_tmdb/tv/1429': {'name': 'Attack on Titan'},
      '$_tmdb/tv/1429/images': _images(
        backdrops: [('/wide.jpg', null, 6)],
        posters: [('/tall.jpg', 'en', 6)],
      ),
    });
    final s = service();
    s.request(_anime());
    await s.idle();
    expect(s.cachedBackdropPath(_anime()), '/wide.jpg');
    s.requestBackdrop(_anime());
    expect(s.waiting, 0);
  });

  test(
    'a later season takes the series backdrop once its year agrees',
    () async {
      adapter = _Adapter({
        _aniZip: _payload(season: 2, airdate: '2017-04-01'),
        '$_tmdb/tv/1429': {'name': 'Attack on Titan'},
        '$_tmdb/tv/1429/season/2': {'air_date': '2017-04-01'},
        '$_tmdb/tv/1429/images': _images(backdrops: [('/series.jpg', null, 6)]),
      });
      final s = service();
      s.requestBackdrop(_anime(malId: 25777));
      await s.idle();
      expect(s.cachedBackdropPath(_anime(malId: 25777)), '/series.jpg');
      // The season poster is a separate lookup (season posters only).
      expect(s.cachedPosterPath(_anime(malId: 25777)), isNull);
    },
  );

  test('a later season whose TMDB year differs gets none', () async {
    adapter = _Adapter({
      _aniZip: _payload(season: 2, airdate: '2017-04-01'),
      '$_tmdb/tv/1429': {'name': 'Attack on Titan'},
      '$_tmdb/tv/1429/season/2': {'air_date': '2019-04-01'},
      '$_tmdb/tv/1429/images': _images(backdrops: [('/series.jpg', null, 6)]),
    });
    final s = service();
    s.requestBackdrop(_anime(malId: 25777));
    await s.idle();
    expect(s.cachedBackdropPath(_anime(malId: 25777)), isNull);
    expect(adapter.count('/images'), 0);
  });

  test('a TMDB movie by id, matched on its name', () async {
    adapter = _Adapter({
      '$_tmdb/movie/603': {'title': 'The Matrix'},
      '$_tmdb/movie/603/images': _images(backdrops: [('/neo.jpg', null, 8)]),
    });
    final movie = MediaItem(
      id: 'tmdb:603',
      title: 'The Matrix',
      url: 'zm://movie/tmdb:603',
      type: ProviderType.movie,
      sourceId: 'zm',
      tmdbId: 603,
    );
    final s = service();
    s.requestBackdrop(movie);
    await s.idle();
    expect(s.cachedBackdropPath(movie), '/neo.jpg');
  });

  test('saved backdrops load from the store on the next launch', () {
    final today = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 86400000;
    store = MemoryTmdbPosterStore({
      'bd:anime:mal:16498': jsonEncode({'p': '/kept.jpg', 'd': today}),
    });
    adapter = _Adapter({});
    final s = service();
    expect(s.cachedBackdropPath(_anime()), '/kept.jpg');
    // A poster is not a backdrop.
    expect(s.cachedPosterPath(_anime()), isNull);
  });
}
