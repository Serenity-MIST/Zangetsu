// Task 11: the Detail screen routes reading-type (manga/novel) titles to the
// reader instead of the video player.
//
// Harness mirrors detail_screen_tv_test.dart's lightweight GetIt stubs (no
// Hive, no platform channels), but pumps the PHONE DetailScreen with
// AppMode(isTv: false). Unlike DetailScreenTv (which reads a DetailCubit from
// an ancestor BlocProvider), DetailScreen builds its own cubit internally, so
// we just pump DetailScreen(item:) directly and let it load.

import 'dart:io';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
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
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/core/models/watch_status.dart';
import 'package:watch_app/core/notify/subscription_store.dart';
import 'package:watch_app/core/playback/list_status_store.dart';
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
import 'package:watch_app/features/detail/detail_screen.dart';
import 'package:watch_app/features/player/mpv_player_pool.dart';
import 'package:watch_app/features/reader/novel_reader_screen.dart';
import 'package:watch_app/features/auth/auth_cubit.dart';

// ── Minimal stubs — no Hive, no platform channels, no network ───────────────

/// Stub [SourceRepository] that returns a pre-built [MediaDetail]. Doesn't
/// implement `chapterText` — a tap into NovelReaderScreen drives it into its
/// own already-tested error state (see novel_reader_test.dart) via the
/// inherited noSuchMethod, which is exactly what we want: we're only proving
/// the PUSH happened, not re-testing the reader's load path.
///
/// `prefetch` calls are recorded (not just no-op'd) so a test can assert
/// _maybePrefetch never fires `sources()`-resolution against a reading
/// title's chapter URL — Finding 1 of the fix round.
class _StubSourceRepository implements SourceRepository {
  _StubSourceRepository(this._detail);
  final MediaDetail _detail;
  final List<String> prefetchCalls = [];
  final List<String> sourceCalls = [];

  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
  // Added with the on-demand resolver: SourceMatcher now asks whether a JS
  // provider is loaded before searching it. These fakes are already "loaded".
  @override
  Future<bool> ensureSourceLoaded(String sourceId) async => true;

  /// "Open in browser" joins a relative chapter key onto this. Empty means the
  /// source has no site, which is the honest default for a stub — the row is
  /// then hidden rather than opening nothing.
  @override
  String baseUrlFor(String sourceId) => '';

  @override
  List<({String id, String name})> get pickableSources => loadedSources;

  @override
  Future<MediaDetail> detail(
    String url, {
    String category = 'sub',
    String? sourceId,
    void Function(MediaDetail partial)? onPartial,
    bool Function()? abandoned,
  }) async => _detail;

  @override
  Future<List<VideoSource>> sources(
    String episodeUrl, {
    String? sourceId,
    bool fast = false,
  }) async {
    sourceCalls.add(episodeUrl);
    return const [
      VideoSource(url: 'https://test/video.m3u8', quality: '1080p'),
    ];
  }

  // The phone mirror sheet (upstream v2.3.7) polls for more links after the
  // fast resolve; this stub has nothing more, so the poll ends at once.
  @override
  Future<({List<VideoSource> sources, bool done})> polledSources(
    String episodeUrl, {
    String? sourceId,
  }) async => (sources: const <VideoSource>[], done: true);

  @override
  void prefetch(String url, {String? sourceId}) {
    prefetchCalls.add(url);
  }

  @override
  String get sourceId => 'test';

  @override
  bool hasSource(String id) => false;

  @override
  String displayName(String id) => id;

  @override
  List<({String id, String name})> get loadedSources => const [];
}

class _FakeTitlePrefs extends TitlePrefsStore {
  @override
  String? category(String s, String u) => null;

  @override
  Future<void> setCategory(String s, String u, String c) async {}

  // _openPlayer now checks for a remembered Stremio link (upstream v2.3.7)
  // before it routes reading titles to the reader; nothing is remembered here.
  @override
  bool hasStremioPreference(String episodeUrl, String showUrl) => false;

  // "Choose link before playing" looks up a remembered server per title;
  // none is remembered in these tests.
  @override
  String? sourceLabel(String sourceId, String showUrl) => null;

  // A server picked from the mirror sheet is remembered; no box to write to.
  @override
  Future<void> setSourceLabel(String s, String u, String l) async {}
}

class _FakeMyListStore implements MyListStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  bool contains(MediaItem m) => false;

  @override
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
}

class _FakeListStatusStore implements ListStatusStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  WatchStatus? statusOf(MediaItem m) => null;

  @override
  final ValueNotifier<int> revision = ValueNotifier<int>(0);
}

class _FakeResumeStore implements ResumeStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  ResumeMark? get(String sourceId, String showId, String episodeId) => null;
}

/// [ReadStore] stub for the Part E (Task 12) resume test — [marks] is keyed
/// by chapterId only (the tests here use a single show), mirroring the shape
/// of a saved {pos,total} mark without touching a real Hive box.
class _FakeReadStore extends ReadStore {
  _FakeReadStore(this.marks);
  final Map<String, ({int pos, int total})> marks;

  @override
  ({int pos, int total})? get(
    String sourceId,
    String showId,
    String chapterId,
  ) => marks[chapterId];

  @override
  Future<void> save(
    String sourceId,
    String showId,
    String chapterId, {
    required int pos,
    required int total,
  }) async {
    marks[chapterId] = (pos: pos, total: total);
  }

  @override
  bool finished(String sourceId, String showId, String chapterId) {
    final m = marks[chapterId];
    if (m == null || m.total <= 0) return false;
    if (m.total == 1000) return m.pos >= 950;
    return m.pos >= m.total - 1;
  }
}

/// Records the showId used for READS and for WRITES separately.
///
/// The plain [_FakeReadStore] keys on chapterId alone, so it cannot notice the
/// two disagreeing — which is exactly the bug this guards: marking a chapter
/// wrote under the video key (item.url) while the row read under the reading
/// key (item.id), so nothing ever dimmed.
class _KeyedReadStore extends ReadStore {
  final List<String> readShowIds = [];
  final List<String> writtenShowIds = [];
  final Set<String> _done = {};

  @override
  ({int pos, int total})? get(String s, String showId, String chapterId) =>
      null;

  @override
  bool finished(String s, String showId, String chapterId) {
    readShowIds.add(showId);
    return _done.contains('$showId::$chapterId');
  }

  @override
  Future<void> setRead(
    String s,
    String showId,
    String chapterId, {
    required bool read,
  }) async {
    writtenShowIds.add(showId);
    final k = '$showId::$chapterId';
    read ? _done.add(k) : _done.remove(k);
  }
}

/// Verifies reading resume uses the resolved provider source, not the
/// metadata/catalogue pseudo-source on [MediaItem].
class _SourceKeyedReadStore extends ReadStore {
  _SourceKeyedReadStore({
    required this.sourceId,
    required this.showId,
    required this.marks,
  });

  final String sourceId;
  final String showId;
  final Map<String, ({int pos, int total})> marks;

  @override
  ({int pos, int total})? get(
    String sourceId,
    String showId,
    String chapterId,
  ) {
    if (sourceId != this.sourceId || showId != this.showId) return null;
    return marks[chapterId];
  }

  @override
  bool finished(String sourceId, String showId, String chapterId) {
    final mark = get(sourceId, showId, chapterId);
    if (mark == null || mark.total <= 0) return false;
    return mark.total == 1000 ? mark.pos >= 950 : mark.pos >= mark.total - 1;
  }
}

/// [ReadHistory] stub for the ReadHistory-fallback resume test — [entry], when
/// set, is what `_readResumeIndex` finds once it falls off the end of an empty
/// [ReadStore]. Doesn't touch Hive (the real ReadHistory only does that inside
/// methods this override bypasses), so no ReadHistory.init() is needed here.
class _FakeReadHistory extends ReadHistory {
  _FakeReadHistory([this.entry]) : super(SupabaseService(), () => null);
  final ReadEntry? entry;

  @override
  ReadEntry? get(String sourceId, String showId) => entry;
}

/// Holds the initial history fetch until after the viewer clicks Read.
class _DelayedReadHistory extends ReadHistory {
  _DelayedReadHistory() : super(SupabaseService(), () => null);
  final pending = Completer<ReadEntry?>();
  ReadEntry? entry;
  @override
  ReadEntry? get(String sourceId, String showId) => entry;
  @override
  Future<ReadEntry?> refreshFromCloud(String sourceId, String showId) async {
    entry = await pending.future;
    return entry;
  }
}

/// Alerts store for the Windows detail page, which shows a subscribe toggle.
/// Nothing is subscribed.
class _FakeSubscriptionStore implements SubscriptionStore {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  bool contains(String sourceId, String url) => false;
}

class _FakeProviderRegistry implements ProviderRegistry {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  ProviderRegistryEntry? entryFor(String sourceId) => null;

  @override
  List<ProviderRegistryEntry> getAll() => const [];
}

class _FakeCloudStreamManager extends ChangeNotifier
    implements CloudStreamManager {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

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

  /// Nothing is downloaded (the Windows page lists saved episodes).
  @override
  List<DownloadRecord> get all => const [];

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

/// Never resolves a trailer — keeps the hero on its static (empty-cover)
/// backdrop so the media_kit-backed `_HeroTrailer` is never built, and
/// avoids a real network call to AniList/TMDB.
class _FakeTrailerService extends TrailerService {
  _FakeTrailerService() : super(Dio());

  @override
  Future<String?> youtubeId({
    required String title,
    String? englishTitle,
    required ProviderType type,
    String? year,
  }) async => null;
}

/// Hive-backed in reality; overrides just the getters _openPlayer's
/// preserved anime path reads, matching the real defaults.
class _FakePlaybackPrefs extends PlaybackPrefs {
  _FakePlaybackPrefs({this.batchStyle = 'classic', this.playerPackage = ''});

  final String playerPackage;
  @override
  String get externalPlayerPackage => playerPackage;
  @override
  bool get styledSubtitles => false;

  final String batchStyle;

  @override
  bool get autoAddToMyList => false;

  @override
  String get defaultCategory => 'sub';

  @override
  String get batchDownloadStyle => batchStyle;

  // "Choose link before playing" (upstream v2.3.7) is read on every
  // _openPlayer call; off, its real default.
  @override
  bool get chooseLinkFirst => false;
}

class _WarmupPool extends MpvPlayerPool {
  int preparations = 0;
  int clears = 0;
  @override
  void warmUp({required bool libass}) => preparations++;
  @override
  Future<void> clear() async => clears++;
}

class _DownloadRepository extends _StubSourceRepository {
  _DownloadRepository(this.sub, this.dub, {this.failDub = false}) : super(sub);
  final bool failDub;
  final MediaDetail sub;
  final MediaDetail dub;
  @override
  Future<MediaDetail> detail(
    String url, {
    String category = 'sub',
    String? sourceId,
    void Function(MediaDetail partial)? onPartial,
    bool Function()? abandoned,
  }) async {
    if (category == 'dub' && failDub) throw StateError('Dub unavailable');
    return category == 'dub' ? dub : sub;
  }

  @override
  Future<List<VideoSource>> sources(
    String url, {
    String? sourceId,
    bool fast = false,
  }) async => const [
    VideoSource(url: 'https://test/a.mp4', label: 'Mirror A', quality: '720p'),
    VideoSource(
      url: 'https://test/b.mp4',
      label: 'Mirror B',
      quality: '720p',
      headers: {'Referer': 'https://test/'},
    ),
  ];
}

class _RecordingDownloads extends _FakeDownloadManager {
  Symbol? method;
  Map<Symbol, dynamic> arguments = {};
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #enqueueSource ||
        invocation.memberName == #enqueueEpisodes) {
      method = invocation.memberName;
      arguments = invocation.namedArguments;
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

// ── Test data ────────────────────────────────────────────────────────────────

const _novelItem = MediaItem(
  id: 'test-novel',
  title: 'Test Novel',
  url: 'http://test/novel',
  type: ProviderType.novel,
  sourceId: 'test',
);

const _novelDetail = MediaDetail(
  id: 'test-novel',
  title: 'Test Novel',
  url: 'http://test/novel',
  type: ProviderType.novel,
  sourceId: 'test',
  episodes: [
    Episode(id: 'c1', title: 'Chapter 1', url: '/c1', number: 1),
    Episode(id: 'c2', title: 'Chapter 2', url: '/c2', number: 2),
  ],
);

/// A source with two scanlation groups: every chapter listed once per group,
/// which is how they really arrive. The row after Alpha's chapter 1 is Beta's
/// chapter 1 — the same chapter again.
const _multiGroupDetail = MediaDetail(
  id: 'test-novel',
  title: 'Test Novel',
  url: 'http://test/novel',
  type: ProviderType.novel,
  sourceId: 'test',
  episodes: [
    Episode(
      id: 'c1a',
      title: 'Chapter 1',
      url: '/c1a',
      number: 1,
      scanlator: 'Alpha',
    ),
    Episode(
      id: 'c1b',
      title: 'Chapter 1',
      url: '/c1b',
      number: 1,
      scanlator: 'Beta',
    ),
    Episode(
      id: 'c2a',
      title: 'Chapter 2',
      url: '/c2a',
      number: 2,
      scanlator: 'Alpha',
    ),
    Episode(
      id: 'c2b',
      title: 'Chapter 2',
      url: '/c2b',
      number: 2,
      scanlator: 'Beta',
    ),
  ],
);

const _animeItem = MediaItem(
  id: 'test-anime',
  title: 'Test Anime',
  url: 'http://test/anime',
  type: ProviderType.anime,
  sourceId: 'test',
);

const _animeDetail = MediaDetail(
  id: 'test-anime',
  title: 'Test Anime',
  url: 'http://test/anime',
  type: ProviderType.anime,
  sourceId: 'test',
  episodes: [
    Episode(id: 'e1', title: 'Episode 1', url: '/e1', number: 1),
    Episode(id: 'e2', title: 'Episode 2', url: '/e2', number: 2),
  ],
);

/// Records pushes so the anime-regression test can prove `_openPlayer`'s
/// original path ran (reached its final `Navigator.push`) WITHOUT actually
/// building `PlayerScreen`'s STATE — which wires up media_kit + a dozen more
/// singletons that have no place in a lightweight widget test. `didPush`
/// fires synchronously as part of `Navigator.push`, before any rebuild, so
/// checking it right after `tester.tap()` (with no follow-up `pump()`) never
/// triggers the destination route's build. Storing the route (not just a
/// count) lets the test call its `builder` directly afterward — that
/// constructs the `PlayerScreen` WIDGET (a plain field-holding object) without
/// ever creating its `State`, so it's safe to assert the concrete type.
class _RecordingNavigatorObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushed = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
  }
}

class _FakeAuthCubit extends Cubit<AuthState> implements AuthCubit {
  _FakeAuthCubit() : super(const AuthState());

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// ── Tests ────────────────────────────────────────────────────────────────────

void main() {
  late Directory readerPrefsDir;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  setUp(() async {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => '/tmp',
        );

    await sl.reset();
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
    sl.registerSingleton<AuthCubit>(_FakeAuthCubit());
    sl.registerSingleton<MyListStore>(_FakeMyListStore());
    sl.registerSingleton<ListStatusStore>(_FakeListStatusStore());
    sl.registerSingleton<ResumeStore>(_FakeResumeStore());
    sl.registerSingleton<ProviderRegistry>(_FakeProviderRegistry());
    sl.registerSingleton<CloudStreamManager>(_FakeCloudStreamManager());
    sl.registerSingleton<DownloadManager>(_FakeDownloadManager());
    sl.registerSingleton<TitlePrefsStore>(_FakeTitlePrefs());
    sl.registerSingleton<PlaybackPrefs>(_FakePlaybackPrefs());
    sl.registerSingleton<TrailerService>(_FakeTrailerService());
    sl.registerSingleton<TrackerHub>(TrackerHub(const []));
    // A real (temp-dir-backed) ReaderPrefs, not a hand-rolled fake — the
    // novel reader reads a growing list of its getters (comfort, typography,
    // pagination…) on mount, and every one already has a sensible default.
    // Same disposable-Hive pattern as read_history_test.dart.
    readerPrefsDir = await Directory.systemTemp.createTemp('reader_prefs_test');
    Hive.init(readerPrefsDir.path);
    await ReaderPrefs.init();
    sl.registerSingleton<ReaderPrefs>(ReaderPrefs());
    // Chapter downloads: the per-chapter download icon reads both on build.
    // The downloader is lazy because it needs the SourceRepository each test
    // registers for itself, after this setUp has run.
    await ChapterDownloadStore.init();
    sl.registerSingleton<ChapterDownloadStore>(ChapterDownloadStore());
    sl.registerLazySingleton<ChapterDownloader>(
      () =>
          ChapterDownloader(sl<SourceRepository>(), sl<ChapterDownloadStore>()),
    );
    // Empty by default (no saved reading position) — the novel test below
    // just needs this registered so _readResumeIndex's sl<ReadStore>() call
    // doesn't blow up; the dedicated resume test overrides it with marks.
    sl.registerSingleton<ReadStore>(_FakeReadStore(const {}));
    // No cloud-synced entry by default — _readResumeIndex falls back to this
    // whenever ReadStore has no local mark, so it must always be registered
    // for a reading title; the dedicated fallback test overrides it.
    sl.registerSingleton<ReadHistory>(_FakeReadHistory());
    // Only needed for the anime test: building the pushed PlayerScreen WIDGET
    // (not its State — see _RecordingNavigatorObserver) still evaluates every
    // sl<T>() in _openPlayer's constructor-argument list, including this one.
    sl.registerSingleton<WatchHistory>(
      WatchHistory(SupabaseService(), () => null),
    );
  });

  tearDown(() async {
    TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await sl.reset();
    await Hive.deleteFromDisk();
    if (await readerPrefsDir.exists()) {
      await readerPrefsDir.delete(recursive: true);
    }
  });

  // Windows desktop page only: its Read button waits for the cloud read
  // history before choosing the chapter. The phone page keeps upstream's
  // behaviour (it opens the chapter shown when Read was pressed).
  testWidgets(
    'Windows: Read clicked before sync finishes uses the newly synced chapter and position',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(800, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      sl.registerSingleton<SourceRepository>(
        _StubSourceRepository(_novelDetail),
      );
      sl.registerSingleton<CatalogueRepository>(sl<SourceRepository>());
      final history = _DelayedReadHistory();
      sl.unregister<ReadHistory>();
      sl.registerSingleton<ReadHistory>(history);
      final positions = _FakeReadStore({});
      sl.unregister<ReadStore>();
      sl.registerSingleton<ReadStore>(positions);
      if (!sl.isRegistered<SubscriptionStore>()) {
        sl.registerSingleton<SubscriptionStore>(_FakeSubscriptionStore());
        addTearDown(() => sl.unregister<SubscriptionStore>());
      }
      await tester.pumpWidget(
        const MaterialApp(home: DetailScreen(item: _novelItem, initialTab: 1)),
      );
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('Read').first);
      await tester.pump();
      expect(find.byType(NovelReaderScreen), findsNothing);
      history.pending.complete(
        ReadEntry(
          sourceId: 'test',
          showId: 'test-novel',
          title: 'Test Novel',
          chapterId: 'mobile-c2',
          chapterUrl: '/mobile/c2',
          chapterNumber: 2,
          pos: 450,
          total: 1000,
          updatedMs: 200,
          type: ProviderType.novel,
        ),
      );
      await tester.pumpAndSettle();
      final reader = tester.widget<NovelReaderScreen>(
        find.byType(NovelReaderScreen),
      );
      expect(reader.startIndex, 1);
      expect(positions.get('test', 'test-novel', 'c2'), (
        pos: 450,
        total: 1000,
      ));
      // Reset inside the body: the binding checks foundation overrides
      // before tear-downs run.
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
