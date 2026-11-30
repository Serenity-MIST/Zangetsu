import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/aniyomi/aniyomi_call_gate.dart';
import 'package:watch_app/core/boot_network.dart';
import 'package:watch_app/core/models/episode.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/core/playback/source_health_store.dart';
import 'package:watch_app/core/provider/js_call_scheduler.dart';
import 'package:watch_app/core/provider/js_engine.dart';
import 'package:watch_app/core/provider/provider_manager.dart';
import 'package:watch_app/core/repository/source_repository.dart';
import 'package:watch_app/core/zmode/match_store.dart';
import 'package:watch_app/core/zmode/playback_resolver.dart';
import 'package:watch_app/core/zmode/source_matcher.dart';
import 'package:watch_app/core/zmode/zmode_source_prefs.dart';

/// How one fake source behaves.
class _Spec {
  const _Spec(
    this.name, {
    this.delay = Duration.zero,
    this.hasEpisode = true,
    this.streams,
  });

  /// Display name; two sources with the same name are the "same site".
  final String name;

  /// How long its episode list takes.
  final Duration delay;

  /// False: the episode list is empty.
  final bool hasEpisode;

  /// Its links; a direct https link by default.
  final List<VideoSource>? streams;
}

/// Sources in candidate order, each answering per its [_Spec]. Counts the
/// episode-list requests so tests can tell whether a source was asked again.
class _Src implements SourceRepository {
  _Src(this.specs, {this.through});

  final Map<String, _Spec> specs;

  /// When set, every episode-list request runs through it (a fake engine
  /// queue or call gate); its future answers null when the call was dropped.
  final Future<Object?> Function(String sourceId, Future<Object?> Function())?
  through;

  /// Episode-list requests per source id.
  final Map<String, int> episodeCalls = {};

  /// Episode-list requests that actually ran, per source id.
  final Map<String, int> episodeRuns = {};

  /// Whether each episode-list request was made in the background JS lane.
  final List<bool> backgroundLane = [];

  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  List<({String id, String name})> get loadedSources => [
    for (final e in specs.entries) (id: e.key, name: e.value.name),
  ];

  @override
  List<({String id, String name})> get pickableSources => loadedSources;

  @override
  bool hasSource(String sourceId) => specs.containsKey(sourceId);

  @override
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  String displayName(String sourceId) => specs[sourceId]?.name ?? sourceId;

  @override
  Future<List<MediaItem>> search(
    String q, {
    String category = 'sub',
    String? sourceId,
  }) async => [
    MediaItem(
      id: sourceId!,
      title: 'FMA',
      url: 'https://$sourceId/show',
      type: ProviderType.anime,
      sourceId: sourceId,
    ),
  ];

  @override
  Future<List<Episode>> episodes(
    String url, {
    String category = 'sub',
    String? sourceId,
  }) async {
    episodeCalls[sourceId!] = (episodeCalls[sourceId] ?? 0) + 1;
    backgroundLane.add(Zone.current[ProviderManager.backgroundKey] == true);
    final spec = specs[sourceId]!;
    Future<Object?> run() async {
      episodeRuns[sourceId] = (episodeRuns[sourceId] ?? 0) + 1;
      await Future<void>.delayed(spec.delay);
      return true;
    }

    final ran = through == null ? await run() : await through!(sourceId, run);
    if (ran == null || !spec.hasEpisode) return const [];
    return [
      for (var n = 1; n <= 3; n++)
        Episode(
          id: '$n',
          title: 'Ep $n',
          number: n.toDouble(),
          url: 'https://$sourceId/ep/$n',
        ),
    ];
  }

  @override
  Future<List<VideoSource>> sources(
    String episodeUrl, {
    String? sourceId,
    bool fast = false,
  }) async =>
      specs[sourceId]!.streams ??
      [VideoSource(url: 'https://$sourceId/stream.m3u8')];
}

const _ep = 'zm://anime/mal:100/ep/2';

void main() {
  late Directory dir;
  late MatchStore store;
  late ZSourcePrefs prefs;
  late SourceHealthStore health;

  Future<void> open() async {
    dir = await Directory.systemTemp.createTemp('auto-resolve-speed');
    Hive.init(dir.path);
    await SourceHealthStore.init();
    health = SourceHealthStore();
    store = await MatchStore.open();
    prefs = await ZSourcePrefs.open();
    JsEngine.debugRunsOffUiIsolateOverride = true;
    PlaybackResolver.debugResetNetworkWatch();
  }

  Future<void> close() async {
    JsEngine.debugRunsOffUiIsolateOverride = null;
    BootConnectivity.instance.offline.value = false;
    PlaybackResolver.debugResetNetworkWatch();
    await Hive.close();
    await dir.delete(recursive: true);
  }

  PlaybackResolver build(_Src src, {Duration? headStart}) {
    final matcher = SourceMatcher(
      sources: src,
      store: store,
      prefs: prefs,
      candidates: (_) => src.loadedSources,
    );
    return PlaybackResolver(
      matcher: matcher,
      sources: src,
      store: store,
      prefs: prefs,
      health: health,
      candidates: (_) => src.loadedSources,
      perSourceBudget: const Duration(seconds: 5),
      relaxedBudget: const Duration(seconds: 5),
      chosenBudget: const Duration(seconds: 5),
      slowGrace: const Duration(milliseconds: 200),
      headStart: headStart ?? const Duration(milliseconds: 100),
    )..bindTitleLookup((_) async => (title: 'FMA', alt: null, malId: 100));
  }

  /// Runs [body] with real timers and a fresh store, on [platform].
  void both(String name, Future<void> Function(bool windows) body) {
    for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
      testWidgets('$name (${platform.name})', (tester) async {
        await tester.runAsync(() async {
          await open();
          try {
            await body(platform == TargetPlatform.windows);
          } finally {
            await close();
          }
        });
      }, variant: TargetPlatformVariant.only(platform));
    }
  }

  both('a ready lower source plays after the top source head start', (
    windows,
  ) async {
    final src = _Src({
      'src-a': const _Spec('Slowpoke', delay: Duration(milliseconds: 900)),
      'src-b': const _Spec('Quickdraw'),
    });
    final r = build(src);
    final first = await r.resolveProgressive(_ep).first;
    // Windows: no longer waits out the slow top source. Phone/TV: unchanged.
    expect(first.match.sourceId, windows ? 'src-b' : 'src-a');
    await Future<void>.delayed(const Duration(milliseconds: 1000));
  });

  both('the one-shot sweep also stops waiting after the head start', (
    windows,
  ) async {
    final src = _Src({
      'src-a': const _Spec('Slowpoke', delay: Duration(milliseconds: 900)),
      'src-b': const _Spec('Quickdraw'),
    });
    final r = build(src);
    final res = await r.resolveForPlayback(_ep);
    expect(res.match.sourceId, windows ? 'src-b' : 'src-a');
    await Future<void>.delayed(const Duration(milliseconds: 1000));
  });

  both('within the head start the top source still wins', (windows) async {
    final src = _Src({
      'src-a': const _Spec('Steady', delay: Duration(milliseconds: 40)),
      'src-b': const _Spec('Quickdraw'),
    });
    final r = build(src, headStart: const Duration(seconds: 2));
    final first = await r.resolveProgressive(_ep).first;
    expect(first.match.sourceId, 'src-a');
  });

  both('the same site installed twice is asked once when the first copy '
      'plays', (windows) async {
    final src = _Src({
      'anikoto': const _Spec('AniKoto', delay: Duration(milliseconds: 30)),
      'ani:anikoto': const _Spec('AniKoto'),
    });
    final r = build(src);
    final res = await r.resolveForPlayback(_ep);
    expect(res.match.sourceId, 'anikoto');
    // Windows holds the second copy back while the first one runs.
    expect(src.episodeCalls['ani:anikoto'], windows ? isNull : 1);
  });

  both('the second copy of a site is tried after the first copy misses', (
    windows,
  ) async {
    final src = _Src({
      'anikoto': const _Spec('AniKoto', hasEpisode: false),
      'ani:anikoto': const _Spec('AniKoto'),
    });
    final r = build(src);
    final res = await r.resolveForPlayback(_ep);
    expect(res.match.sourceId, 'ani:anikoto');
    expect(src.episodeCalls['ani:anikoto'], 1);
  });

  both('the progressive pass also tries the second copy after a miss', (
    windows,
  ) async {
    final src = _Src({
      'anikoto': const _Spec('AniKoto', hasEpisode: false),
      'ani:anikoto': const _Spec('AniKoto'),
    });
    final r = build(src);
    final first = await r.resolveProgressive(_ep).first;
    expect(first.match.sourceId, 'ani:anikoto');
  });

  // Windows plays torrents through its desktop engine, like Android does, so
  // a torrent answer is a real answer on every platform.
  both('a torrent-only answer counts as links', (windows) async {
    final src = _Src({
      'src-a': const _Spec(
        'Seeder',
        streams: [VideoSource(url: 'magnet:?xt=urn:btih:abc')],
      ),
      'src-b': const _Spec('Quickdraw', delay: Duration(milliseconds: 20)),
    });
    final r = build(src);
    final res = await r.resolveForPlayback(_ep, fast: true);
    expect(res.match.sourceId, 'src-a');
  });

  both('torrent links stay in the progressive pool', (windows) async {
    final src = _Src({
      'src-a': const _Spec(
        'Mixed',
        streams: [
          VideoSource(url: 'magnet:?xt=urn:btih:abc'),
          VideoSource(url: 'https://src-a/stream.m3u8'),
        ],
      ),
    });
    final r = build(src);
    final last = await r.resolveProgressive(_ep).last;
    expect(last.streams.map((s) => s.url), [
      'magnet:?xt=urn:btih:abc',
      'https://src-a/stream.m3u8',
    ]);
  });

  testWidgets(
    'Windows: Play joins the show page warm-up instead of asking again',
    (tester) async {
      await tester.runAsync(() async {
        await open();
        try {
          final src = _Src({
            'src-a': const _Spec('Matched', delay: Duration(milliseconds: 150)),
            'src-b': const _Spec('Other', hasEpisode: false),
          });
          final r = build(src);
          unawaited(r.prefetchMatched(_ep, 'src-a'));
          await Future<void>.delayed(const Duration(milliseconds: 20));
          final first = await r.resolveProgressive(_ep).first;
          expect(first.match.sourceId, 'src-a');
          expect(src.episodeCalls['src-a'], 1);
          // The warm-up is not in the background JS lane, so once joined its
          // calls do not queue behind the sweep's own.
          expect(src.backgroundLane, everyElement(isFalse));
        } finally {
          await close();
        }
      });
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Windows: a warm-up never sweeps other sources and is dropped when the '
    'page closes',
    (tester) async {
      await tester.runAsync(() async {
        await open();
        try {
          final src = _Src({
            'src-a': const _Spec(
              'Matched',
              delay: Duration(milliseconds: 100),
              hasEpisode: false,
            ),
            'src-b': const _Spec('Other'),
          });
          final r = build(src);
          final warm = r.prefetchMatched(_ep, 'src-a');
          // Let it reach the source before the page closes.
          await Future<void>.delayed(const Duration(milliseconds: 20));
          r.cancelPrefetch(_ep);
          await warm;
          // Only the matched source was asked, even though it had nothing.
          expect(src.episodeCalls.keys.toList(), ['src-a']);
          // Nothing was kept: Play asks the matched source afresh.
          final res = await r.resolveForPlayback(_ep);
          expect(res.match.sourceId, 'src-b');
          expect(src.episodeCalls['src-a'], 2);
        } finally {
          await close();
        }
      });
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Windows: closing the page drops a warm-up JS call still queued',
    (tester) async {
      await tester.runAsync(() async {
        await open();
        try {
          final engine = JsCallScheduler();
          final src = _Src(
            {'src-a': const _Spec('Matched')},
            through: (id, run) async {
              try {
                return await engine.enqueue<Object?>(id, 'getEpisodes', run);
              } on ProviderCallAbandoned {
                return null;
              }
            },
          );
          final r = build(src);
          // Something else holds the serial engine.
          final busy = Completer<void>();
          final blocker = engine.enqueue<void>('other', 'load', () => busy.future);
          final warm = r.prefetchMatched(_ep, 'src-a');
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(src.episodeCalls['src-a'], 1);
          r.cancelPrefetch(_ep);
          busy.complete();
          await blocker;
          await warm;
          // Queued, then dropped: it never reached the engine.
          expect(src.episodeRuns['src-a'], isNull);
        } finally {
          await close();
        }
      });
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'Windows: leaving the player drops the queued calls of a joined warm-up',
    (tester) async {
      await tester.runAsync(() async {
        await open();
        try {
          final gate = AniyomiCallGate(maxParallel: 1);
          final src = _Src(
            {'src-a': const _Spec('Matched')},
            through: (id, run) => gate.run('getEpisodes:$id', () async {
              await run();
              return 'ok';
            }),
          );
          final r = build(src);
          // Something else holds the only slot.
          final busy = Completer<void>();
          final blocker = gate.run('other', () async {
            await busy.future;
            return null;
          });
          final warm = r.prefetchMatched(_ep, 'src-a');
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(gate.waiting, 1);
          // Play joins the warm-up (its waiting call is promoted)...
          final sub = r.resolveProgressive(_ep).listen(
            (_) {},
            onError: (Object _) {},
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(src.episodeCalls['src-a'], 1);
          // ...and the viewer leaves before the call got a slot.
          r.abortSweeps();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(gate.waiting, 0);
          busy.complete();
          await blocker;
          await warm;
          expect(src.episodeRuns['src-a'], isNull);
          await sub.cancel();
        } finally {
          await close();
        }
      });
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
