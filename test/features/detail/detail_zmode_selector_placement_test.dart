import 'package:watch_app/core/metadata/episode_metadata_service.dart';
import 'package:watch_app/core/zmode/metadata_repository.dart';
import 'package:watch_app/core/zmode/zmode_ids.dart';
// Task 18 Part B: MatchLine moved from below the synopsis into the actions
// column, right under Play/Download. Harness mirrors
// reading_detail_routing_test.dart's lightweight GetIt stubs (no Hive boxes
// beyond MatchStore/ReaderPrefs, no platform channels) and pumps the PHONE
// DetailScreen directly.

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/ui/route_observer.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/download/chapter_download_store.dart';
import 'package:watch_app/core/download/chapter_downloader.dart';
import 'package:watch_app/core/download/download_manager.dart';
import 'package:watch_app/core/download/download_record.dart';
import 'package:watch_app/core/models/episode.dart';
import 'package:watch_app/core/models/media_detail.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/models/watch_status.dart';
import 'package:watch_app/core/playback/list_status_store.dart';
import 'package:watch_app/core/playback/filler_service.dart';
import 'package:watch_app/core/playback/my_list.dart';
import 'package:watch_app/core/playback/playback_prefs.dart';
import 'package:watch_app/core/playback/resume_store.dart';
import 'package:watch_app/core/playback/title_prefs.dart';
import 'package:watch_app/core/playback/watch_history.dart';
import 'package:watch_app/core/provider/cloudstream_provider.dart';
import 'package:watch_app/core/provider/base_provider.dart';
import 'package:watch_app/core/provider/provider_registry.dart';
import 'package:watch_app/core/reading/read_history.dart';
import 'package:watch_app/core/reading/read_store.dart';
import 'package:watch_app/core/reading/reader_prefs.dart';
import 'package:watch_app/core/repository/catalogue_repository.dart';
import 'package:watch_app/core/repository/source_repository.dart';
import 'package:watch_app/core/supabase/supabase_service.dart';
import 'package:watch_app/core/tracker/tracker_hub.dart';
import 'package:watch_app/core/trailer/trailer_service.dart';
import 'package:watch_app/core/zmode/match_store.dart';
import 'package:watch_app/core/zmode/zmode_source_prefs.dart';
import 'package:watch_app/core/zmode/source_matcher.dart';
import 'package:watch_app/features/detail/detail_screen.dart';

// ── Minimal stubs — same shapes as reading_detail_routing_test.dart ────────

/// Supplies the catalogue label used by canonical detail actions.
class _MetadataLabel implements MetadataRepository {
  @override
  String nameForKind(ZKind kind) => 'AniList';
  @override
  String displayName(String sourceId) => 'AniList';
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubSourceRepository implements SourceRepository {
  _StubSourceRepository(
    this._detail, {
    this.sourceList = const [],
    this.detailGate,
    this.searchStartedBySource,
    this.searchGates,
  });
  final MediaDetail _detail;
  final List<({String id, String name})> sourceList;
  final Completer<void>? detailGate;
  final Map<String, Completer<void>>? searchStartedBySource;
  final Map<String, Completer<List<MediaItem>>>? searchGates;
  final searchQueries = <String>[];
  final searchedSources = <String?>[];

  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  @override
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  List<({String id, String name})> get pickableSources => loadedSources;

  @override
  Future<MediaDetail> detail(
    String url, {
    String category = 'sub',
    String? sourceId,
    void Function(MediaDetail partial)? onPartial,
    bool Function()? abandoned,
  }) async {
    if (detailGate != null) await detailGate!.future;
    onPartial?.call(_detail);
    return _detail;
  }

  @override
  Future<List<MediaItem>> search(
    String query, {
    String category = 'sub',
    String? sourceId,
  }) async {
    searchQueries.add(query);
    searchedSources.add(sourceId);
    final started = searchStartedBySource?[sourceId];
    if (started != null && !started.isCompleted) {
      started.complete();
    }
    return await searchGates?[sourceId]?.future ?? const [];
  }

  @override
  void prefetch(String url, {String? sourceId}) {}

  @override
  String get sourceId => 'test';

  @override
  bool hasSource(String id) => sourceList.any((source) => source.id == id);

  @override
  String displayName(String id) => id;

  @override
  List<({String id, String name})> get loadedSources => sourceList;

  @override
  String baseUrlFor(String sourceId) => 'https://example.test';
}

class _FakeTitlePrefs extends TitlePrefsStore {
  @override
  String? category(String s, String u) => null;

  @override
  Future<void> setCategory(String s, String u, String c) async {}
}

class _FakeMyListStore implements MyListStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  bool contains(MediaItem m) => false;

  @override
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
}

class _FakeListStatusStore implements ListStatusStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  WatchStatus? statusOf(MediaItem m) => null;

  @override
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
}

class _FakeResumeStore implements ResumeStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  ResumeMark? get(String sourceId, String showId, String episodeId) => null;
}

class _FakeProviderRegistry implements ProviderRegistry {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  ProviderRegistryEntry? entryFor(String sourceId) => null;

  @override
  List<ProviderRegistryEntry> getAll() => const [];
}

class _FakeCloudStreamManager extends ChangeNotifier
    implements CloudStreamManager {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  BaseProvider? get(String sourceId) => null;

  @override
  String? repoNameForSourceId(String sourceId) => null;

  @override
  List<CloudStreamProvider> get enabled => const [];
}

class _FakeDownloadManager extends ChangeNotifier implements DownloadManager {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  @override
  DownloadRecord? recordFor(String sourceId, String showId, String episodeId, {String? category}) =>
      null;

  @override
  Future<DownloadRecord?> finishedForEpisode({
    required String sourceId,
    required String showId,
    required String episodeId,
    String? episodeUrl,
    int? malId,
    int? tmdbId,
    bool tmdbIsTv = false,
    int? anilistId,
    double? episodeNumber,
    String? category,
    int? season,
  }) async => null;
}

class _FakeTrailerService extends TrailerService {
  _FakeTrailerService({this.result}) : super(Dio());

  @override
  Future<({String video, String audio})?> streamUrlHd(String youtubeId) async =>
      (
        video: 'https://example.test/hd.mp4',
        audio: 'https://example.test/audio.m4a',
      );

  final Future<String?>? result;
  int streamCalls = 0;

  @override
  Future<String?> streamUrl(String youtubeId, {bool low = false}) async {
    streamCalls++;
    return 'https://example.test/trailer.mp4';
  }

  @override
  Future<String?> youtubeId({
    required String title,
    String? englishTitle,
    required ProviderType type,
    String? year,
  }) async => result;
}

class _FakePlaybackPrefs extends PlaybackPrefs {
  _FakePlaybackPrefs();
  @override
  bool get autoplayTrailer => true;

  @override
  bool get trailerHd => false;

  @override
  bool get autoAddToMyList => false;

  @override
  String get defaultCategory => 'sub';
}

// ── Test data ────────────────────────────────────────────────────────────

// sourceId is deliberately left as the plain stub id, not ZmodeIds.sourceId
// ('zm') — the Part B gate this suite exercises is purely URL-based
// (ZmodeIds.isZ reads widget.item.url), and a real 'zm' sourceId would also
// route the Details-tab source label through MetadataRepository, which this
// lightweight harness has no need to register.
const _zmItem = MediaItem(
  id: 'zm-anime',
  title: 'Z Mode Anime',
  url: 'zm://anime/mal:5114',
  type: ProviderType.anime,
  sourceId: 'test',
);

const _zmDetail = MediaDetail(
  id: 'zm-anime',
  title: 'Z Mode Anime',
  url: 'zm://anime/mal:5114',
  type: ProviderType.anime,
  sourceId: 'test',
  // No malId — a non-null one drives _ensureFiller into a real Tenrai
  // network call (FillerService.instance is a hardcoded singleton, not
  // injectable here), which never resolves inside a widget test's pump.
  description: 'A synopsis long enough to render its own section.',
  episodes: [Episode(id: 'e1', title: 'Episode 1', url: '/e1', number: 1)],
);

const _plainItem = MediaItem(
  id: 'test-anime',
  title: 'Test Anime',
  url: 'http://test/anime',
  type: ProviderType.anime,
  sourceId: 'test',
);

const _plainDetail = MediaDetail(
  id: 'test-anime',
  title: 'Test Anime',
  url: 'http://test/anime',
  type: ProviderType.anime,
  sourceId: 'test',
  description: 'A synopsis long enough to render its own section.',
  episodes: [Episode(id: 'e1', title: 'Episode 1', url: '/e1', number: 1)],
);

void main() {
  late ZSourcePrefs prefs;
  late Directory tempDir;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  setUp(() async {
    // Canonical MAL ids are now recovered from the URL; keep this layout
    // fixture independent of the unrelated live Jikan enrichment request.
    FillerService.instance.debugSeedCache(5114, const {});
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => '/tmp',
        );

    await sl.reset();
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
    sl.registerSingleton<MyListStore>(_FakeMyListStore());
    sl.registerSingleton<ListStatusStore>(_FakeListStatusStore());
    sl.registerSingleton<ResumeStore>(_FakeResumeStore());
    sl.registerSingleton<ProviderRegistry>(_FakeProviderRegistry());
    sl.registerSingleton<CloudStreamManager>(_FakeCloudStreamManager());
    sl.registerSingleton<DownloadManager>(_FakeDownloadManager());
    sl.registerSingleton<TitlePrefsStore>(_FakeTitlePrefs());
    sl.registerSingleton<PlaybackPrefs>(_FakePlaybackPrefs());
    sl.registerSingleton<TrailerService>(_FakeTrailerService());
    sl.registerSingleton<EpisodeMetadataService>(EpisodeMetadataService(Dio()));
    sl.registerSingleton<MetadataRepository>(_MetadataLabel());
    sl.registerSingleton<TrackerHub>(TrackerHub(const []));

    tempDir = await Directory.systemTemp.createTemp('detail_zmode_test');
    Hive.init(tempDir.path);
    await ReaderPrefs.init();
    await ReadHistory.init();
    sl.registerSingleton<ReaderPrefs>(ReaderPrefs());
    await ChapterDownloadStore.init();
    sl.registerSingleton<ChapterDownloadStore>(ChapterDownloadStore());
    sl.registerLazySingleton<ChapterDownloader>(
      () =>
          ChapterDownloader(sl<SourceRepository>(), sl<ChapterDownloadStore>()),
    );
    sl.registerSingleton<ReadStore>(_FakeReadStore());
    sl.registerSingleton<ReadHistory>(
      ReadHistory(SupabaseService(), () => null),
    );
    sl.registerSingleton<WatchHistory>(
      WatchHistory(SupabaseService(), () => null),
    );

    // MatchLine's own dependencies — the source list is empty, so it settles
    // straight into the "no source" state without any async matcher work.
    final matchStore = await MatchStore.open();
    prefs = await ZSourcePrefs.open();
    sl.registerSingleton<MatchStore>(matchStore);
    sl.registerSingleton<ZSourcePrefs>(prefs);
  });

  tearDown(() async {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await sl.reset();
    await Hive.deleteFromDisk();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<void> pumpDetail(
    WidgetTester tester,
    MediaItem item,
    MediaDetail detail, {
    _StubSourceRepository? source,
    bool entering = false,
    int initialTab = 1,
  }) async {
    final stub = source ?? _StubSourceRepository(detail);
    sl.registerSingleton<SourceRepository>(stub);
    sl.registerSingleton<CatalogueRepository>(sl<SourceRepository>());
    sl.registerSingleton<SourceMatcher>(
      SourceMatcher(
        sources: stub,
        store: sl<MatchStore>(),
        prefs: sl<ZSourcePrefs>(),
        candidates: (_) => stub.loadedSources,
      ),
    );

    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [appRouteObserver],
        home: entering
            ? Builder(
                builder: (context) => TextButton(
                  onPressed: () => Navigator.of(context).push(
                    PageRouteBuilder<void>(
                      transitionDuration: const Duration(seconds: 1),
                      pageBuilder: (_, _, _) =>
                          DetailScreen(item: item, initialTab: initialTab),
                    ),
                  ),
                  child: const Text('Open detail'),
                ),
              )
            : DetailScreen(item: item, initialTab: initialTab),
      ),
    );
    if (entering) {
      await tester.tap(find.text('Open detail'));
      await tester.pump();
    }
    await tester.pump(); // let the cubit's load() resolve
    await tester.pump(); // MatchLine's own build-time resolve, if any
  }

  testWidgets('a late trailer lookup does not start after leaving detail', (
    tester,
  ) async {
    final trailer = Completer<String?>();
    final service = _FakeTrailerService(result: trailer.future);
    await sl.unregister<TrailerService>();
    sl.registerSingleton<TrailerService>(service);
    await pumpDetail(tester, _plainItem, _plainDetail, entering: true);
    await tester.pumpWidget(const SizedBox.shrink());
    trailer.complete('late-trailer');
    await tester.pump();
    expect(service.streamCalls, 0);
    expect(tester.takeException(), isNull);
  });

}

/// Empty [ReadStore] — the detail screen's resume-index lookup needs one
/// registered even though this suite only ever pumps anime (non-reading)
/// items.
class _FakeReadStore extends ReadStore {
  @override
  ({int pos, int total})? get(
    String sourceId,
    String showId,
    String chapterId,
  ) => null;

  @override
  bool finished(String sourceId, String showId, String chapterId) => false;
}
