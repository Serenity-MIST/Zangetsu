import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:equatable/equatable.dart';
import 'package:gal/gal.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle, PlatformException;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../../core/platform/app_paths.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import '../../core/download/folder_manifest.dart';

import '../../core/desktop/desktop_hang_watch.dart';
import '../../core/desktop/desktop_media_keys.dart';
import '../../core/desktop/desktop_native.dart';
import '../../core/desktop/desktop_prefs.dart';
// Windows only: Cloudflare cookie headers for mpv (R1) and the "this source
// uses an Android feature" dead-end wording (B2).
import '../../core/desktop/desktop_extension_unsupported.dart';
import '../../core/desktop/desktop_stream_headers.dart';
import '../../core/di/injector.dart';
import '../../core/discord/discord_presence.dart';
import '../../core/discord/discord_rpc.dart';
import '../../core/download/subtitle_sidecars.dart'
    show kUnlabelledSubtitle, usableSubtitlesFor;
import '../../core/boot_network.dart';
import '../../core/download/download_manager.dart';
import '../../core/download/subtitle_backfill.dart';
import '../downloads/downloaded_episode_playback.dart'
    show offlineSubtitleTracks;
import '../../core/share/share_link.dart';
import '../../core/logging/app_logger.dart';
import '../../core/metadata/episode_metadata_service.dart';
import '../../core/metadata/metadata_enrichment.dart';
import '../../core/tracker/tracker_hub.dart';
import '../../core/tracker/simkl_playback_session.dart';
import '../../core/models/episode.dart';
import '../../core/models/episode_title.dart';
import '../../core/models/media_detail.dart';
import '../../core/models/provider_info.dart';
import '../../core/models/video_source.dart';
import '../../core/playback/hls.dart';
import '../../core/playback/list_auto_status.dart';
import '../../core/models/watch_status.dart';
import '../../core/playback/playback_prefs.dart';
import '../../core/playback/source_health_store.dart';
import '../../core/playback/filler_service.dart';
import '../../core/playback/skip_service.dart';
import '../../core/playback/subtitle_language.dart';
import '../../core/torrent/desktop_torrent_playback.dart';
import '../../core/torrent/torrent_prefs.dart';
import '../../core/torrent/torrent_service.dart';
import '../../core/torrent/torrent_util.dart';
import '../../core/playback/resume_store.dart';
import '../../core/playback/source_selection.dart';
import '../../core/playback/title_prefs.dart';
import '../../core/playback/watch_history.dart';
import '../../core/playback/subtitle_download_service.dart';
import '../../core/playback/subtitle_translate_service.dart';
import 'mpv_player_pool.dart';
import '../../core/repository/catalogue_repository.dart';
import '../../core/repository/source_repository.dart';
import '../../core/stremio/stremio_manager.dart';
import '../../core/stremio/stremio_subtitles.dart';
import '../../core/privacy/incognito_mode.dart';
import '../../core/stremio/stremio_ref.dart';
import '../../core/zmode/playback_resolver.dart';
import '../../core/zmode/source_matcher.dart';
import '../../core/zmode/zmode_ids.dart';
import '../watch_together/model/room_state.dart';
import 'color_profiles.dart';
import 'shader_presets.dart';
import 'subtitle_font_service.dart';
import 'subtitle_style.dart' show libassOutline;
import 'player_lifecycle.dart';
import 'playback_failover.dart';
// Windows-only recovery rules (safe second try, fresh links, end-of-video
// resume mark), kept as plain functions for tests.
import 'desktop_playback_recovery.dart';
import 'desktop_late_mirrors.dart';
import 'player_engine_fallback.dart';
import '../../l10n/l10n.dart';

/// The mpv video output (renderer) to create the player with, from the user's
/// Video renderer setting.
///
/// 'auto' is the default and reproduces the expression this replaced exactly —
/// gpu-next only while Anime4K is on, otherwise null so media_kit picks its own
/// default (gpu). So an install that never touches the setting behaves as
/// before. The Windows build is never in TV mode, so `isTv` is always false.
///
/// mpv can't switch `vo` on a live player, so this is read once per open — a
/// change only takes effect the next time the player is opened.
String? _resolveVideoOutput() => resolveVideoOutput(
  isTv: false,
  isWindows: Platform.isWindows,
  choice: sl<PlaybackPrefs>().videoOutput,
  shaderStyle: sl<PlaybackPrefs>().videoShaderStyle,
);

/// The decoder to hand media_kit at VideoController creation — Apple only.
///
/// media_kit applies its OWN default when this is null, and on Apple that
/// default lands AFTER [_configureMpv]'s write and replaces it, so the decoder
/// the user picked never reaches mpv. Passing it here makes our value the one
/// that gets applied.
///
/// Windows has the same race: media_kit writes its own `hwdec=auto` after an
/// awaited handle/decoder query, which can land after [_configureMpv]. So the
/// Video decoder setting is passed here too and applies on the first open.
///
/// Null everywhere else ON PURPOSE. Android's media_kit default is `auto-safe`
/// — and `no` when it detects an emulator, which is what keeps video working on
/// emulators. Overriding that would take the emulator fallback away, so Android
/// keeps exactly the behaviour it ships with today.
String? _configHwdec() =>
    configHwdecFor(currentDecoderPlatform, () => sl<PlaybackPrefs>().hwdecValue);

/// Pure form of [_configHwdec]: the creation-time `hwdec` for [platform].
/// [hwdec] is only read for the platforms that pass it.
@visibleForTesting
String? configHwdecFor(DecoderPlatform platform, String Function() hwdec) =>
    switch (platform) {
      DecoderPlatform.apple || DecoderPlatform.windows => hwdec(),
      _ => null,
    };

/// The software-decoder (libavcodec) options for this platform. Phones and
/// TV keep the light settings they always had (4 threads, loop filter skipped
/// on non-key frames, fast decode). Windows gets full-quality decoding: as
/// many threads as the PC has, the loop filter always on, and no fast paths,
/// because the light settings visibly smear and block up the picture.
@visibleForTesting
Map<String, String> lavcDecodeOptions(bool isWindows) => isWindows
    ? const {
        'vd-lavc-threads': '0',
        'vd-lavc-skiploopfilter': 'default',
        'vd-lavc-fast': 'no',
      }
    : const {
        'vd-lavc-threads': '4',
        'vd-lavc-skiploopfilter': 'nonkey',
        'vd-lavc-fast': 'yes',
      };

/// Windows: true for a video bigger than 1440p (a 4K film). Only these get
/// the light handling below; 1080p and 1440p keep full-size output.
bool isAbove1440p(int width, int height) =>
    width * height > 2560 * 1440 || width > 2560 || height > 1440;

/// Windows: the mpv `framedrop` value for a video.
///
/// A video above 1440p that is decoded in software ([hwdec] null, empty or
/// "no") may also drop frames in the decoder (`decoder+vo`), so a CPU that
/// cannot keep up with a 4K film shows a moving picture instead of falling
/// further behind. With a hardware decoder active, mpv's decoder frame
/// dropping can cause short corruption or stutter on some drivers, so it keeps
/// mpv's normal `vo` dropping, the same as every smaller video.
@visibleForTesting
String windowsFramedropMode({required bool big, String? hwdec}) {
  if (!big) return 'vo';
  final h = hwdec?.trim() ?? '';
  final software = h.isEmpty || h == 'no';
  return software ? 'decoder+vo' : 'vo';
}

/// Windows: the size media_kit should render a video above 1440p at, or null
/// to keep the video's own size.
///
/// On the Windows hardware path mpv draws every frame into a texture as big
/// as the video, and Flutter then shrinks it to the player box. For a
/// 3840x2160 film that is four times the work of 1080p on every frame, which
/// a weak Intel iGPU could not finish in time (the picture stayed black). No
/// screen shows more pixels than it has, so a video above 1440p is drawn at
/// most at the size of the largest screen (at least 1920x1080), keeping its
/// shape. mpv then does the shrinking itself, with its own good scaler.
/// A 4K screen still gets the full 4K picture.
@visibleForTesting
(int, int)? windowsRenderCap({
  required int videoWidth,
  required int videoHeight,
  required int screenWidth,
  required int screenHeight,
}) {
  if (videoWidth <= 0 || videoHeight <= 0) return null;
  if (!isAbove1440p(videoWidth, videoHeight)) return null;
  final boxW = screenWidth < 1920 ? 1920 : screenWidth;
  final boxH = screenHeight < 1080 ? 1080 : screenHeight;
  final scaleW = boxW / videoWidth;
  final scaleH = boxH / videoHeight;
  final scale = scaleW < scaleH ? scaleW : scaleH;
  if (scale >= 1) return null;
  final w = (videoWidth * scale).round();
  final h = (videoHeight * scale).round();
  return (w < 1 ? 1 : w, h < 1 ? 1 : h);
}

/// True when at least one episode has no real name: neither the source's
/// title nor a looked-up one (a bare "Episode 3" does not count as a name).
@visibleForTesting
bool episodesMissingNames(List<Episode> episodes) =>
    episodes.any((e) => episodeDisplayTitle(e) == null);

/// True when an mpv log line means the Anime4K shaders could not load,
/// compile or render. Only error-level video-output lines count, so a normal
/// network or decoder error never switches the enhancement off.
@visibleForTesting
bool isShaderFailureLog(String prefix, String level, String text) {
  if (level != 'error' && level != 'fatal') return false;
  if (!prefix.startsWith('vo')) return false;
  final t = text.toLowerCase();
  return t.contains('shader') ||
      t.contains('glsl') ||
      t.contains('failed rendering frame');
}

/// Position at which the next episode starts resolving in the background:
/// 5 minutes before the end, or at 85% when that is sooner, never before a
/// quarter of a short video.
@visibleForTesting
Duration nextEpisodePrefetchAt(Duration duration) {
  final fiveMinLeft = duration - const Duration(minutes: 5);
  final share = duration * 0.85;
  final floor = duration * 0.25;
  final at = fiveMinLeft < share ? fiveMinLeft : share;
  return at < floor ? floor : at;
}

/// Immutable view-state for the player screen: exactly the fields the UI
/// rebuilds on. These used to drive `notifyListeners()` on the old
/// `ChangeNotifier`; they are now emitted by [PlayerCubit].
///
/// Live playback values (position/playing/buffering/duration) are NOT here —
/// the screen still binds those directly off `player.stream.*` so the engine
/// behaviour is untouched.
class PlayerState extends Equatable {
  const PlayerState({
    this.loadingSources = false,
    this.error,
    this.sources = const [],
    this.active,
    this.qualities = const [],
    this.activeQuality,
    this.currentIndex = 0,
    this.tracks = const Tracks(),
    this.torrentPhase,
    this.loadingAddonSubtitles = false,
    this.addonSubtitlesChecked = false,
  });

  /// True while sources for the current episode are being resolved.
  final bool loadingSources;

  /// Non-null when sources couldn't be resolved/played (drives the retry UI).
  final String? error;

  /// Resolved sources for the current episode.
  final List<VideoSource> sources;

  /// The source currently opened in the engine.
  final VideoSource? active;

  /// HLS-master quality variants (empty unless a multi-variant master exists).
  final List<HlsVariant> qualities;

  /// Selected HLS variant; null = Auto (the adaptive master).
  final HlsVariant? activeQuality;

  /// Index into the episode list of the currently-open episode.
  final int currentIndex;

  /// Available audio/sub/video tracks for the open media (driven by
  /// `player.stream.tracks`).
  final Tracks tracks;

  /// Non-null while a torrent source is being prepared — the human status to
  /// show as a buffering overlay ("Finding peers…", "Buffering 12%"). Null for
  /// every non-torrent source, so normal playback is unaffected.
  final String? torrentPhase;
  final bool loadingAddonSubtitles;
  final bool addonSubtitlesChecked;

  PlayerState copyWith({
    bool? loadingSources,
    String? Function()? error,
    List<VideoSource>? sources,
    VideoSource? Function()? active,
    List<HlsVariant>? qualities,
    HlsVariant? Function()? activeQuality,
    int? currentIndex,
    Tracks? tracks,
    String? Function()? torrentPhase,
    bool? loadingAddonSubtitles,
    bool? addonSubtitlesChecked,
  }) => PlayerState(
    loadingSources: loadingSources ?? this.loadingSources,
    error: error != null ? error() : this.error,
    sources: sources ?? this.sources,
    active: active != null ? active() : this.active,
    qualities: qualities ?? this.qualities,
    activeQuality: activeQuality != null ? activeQuality() : this.activeQuality,
    currentIndex: currentIndex ?? this.currentIndex,
    tracks: tracks ?? this.tracks,
    torrentPhase: torrentPhase != null ? torrentPhase() : this.torrentPhase,
    loadingAddonSubtitles: loadingAddonSubtitles ?? this.loadingAddonSubtitles,
    addonSubtitlesChecked: addonSubtitlesChecked ?? this.addonSubtitlesChecked,
  );

  @override
  List<Object?> get props => [
    loadingSources,
    error,
    sources,
    active,
    qualities,
    activeQuality,
    currentIndex,
    tracks,
    torrentPhase,
    loadingAddonSubtitles,
    addonSubtitlesChecked,
  ];
}

/// Pure merge core behind [PlayerCubit.mergeArrivedStreams], kept top-level
/// so it is unit-testable without a media_kit player (a [PlayerCubit] cannot
/// be constructed under `flutter test` — `Player()` needs native init).
///
/// [arrivals] is the cumulative known-streams list in final-list order (what
/// `PlaybackResolver.resolveProgressive` yields per event), NOT just the
/// delta: the merged list follows arrival order. Entries already open keep
/// their SAME objects — the Sources sheet marks the playing row by value
/// equality against `state.active`, and rebuilding those would drop the tick
/// (same invariant as `PlayerCubit._pollForMoreSources`). Duplicate URLs
/// collapse to their first arrival; open entries the arrivals omit are kept.
List<VideoSource> mergeArrivedSourceLists(
  List<VideoSource> current,
  List<VideoSource> arrivals,
) {
  // Identity is the WHOLE entry, not the URL.
  //
  // Keying on url alone quietly threw away real choices: two sources can hand
  // back one link under two different quality labels, and dropping the second
  // removed a quality the viewer could otherwise have picked. Everything that
  // makes an entry a distinct option is in the key, so a duplicate is only
  // collapsed when it really is the same option offered twice.
  String keyOf(VideoSource s) => [
    s.url,
    s.quality ?? '',
    s.container.name,
    s.kind.name,
    s.audioLang ?? '',
    s.subtitles.map((e) => '${e.lang}|${e.label}|${e.url}').join('\u0001'),
    (s.headers ?? const <String, String>{}).entries
        .map((e) => '${e.key}=${e.value}')
        .join('\u0001'),
  ].join('\u0000');

  // Prefer the object already in the list, so the Sources sheet's tick on the
  // playing row keeps matching by identity — that tick is why the
  // substitution exists at all.
  final existing = <String, VideoSource>{for (final s in current) keyOf(s): s};
  final seen = <String>{};
  final merged = <VideoSource>[];
  for (final s in arrivals) {
    final k = keyOf(s);
    if (!seen.add(k)) continue;
    merged.add(existing[k] ?? s);
  }
  // Anything already open that the newest list didn't repeat is KEPT, in the
  // position it already held — not appended at the end, which is what the old
  // url-keyed version did to every straggler.
  for (final s in current) {
    if (seen.add(keyOf(s))) merged.add(s);
  }
  return merged;
}

/// True when two source lists carry the same URLs in the same order — the
/// no-change check that lets [PlayerCubit.mergeArrivedStreams] skip a
/// pointless emit (and picker rebuild).
bool _sameUrlOrder(List<VideoSource> a, List<VideoSource> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].url != b[i].url) return false;
  }
  return true;
}

/// Owns a media_kit [Player] for one watch session: opens a source with its
/// headers + subtitles, persists resume position, advances on completion, and
/// falls through to the next source if one fails to start (covers dead/DRM
/// sources).
class PlayerCubit extends Cubit<PlayerState> {
  PlayerCubit({
    required this.sourceId,
    required this.episodes,
    required this.resume,
    required Future<List<VideoSource>> Function(String episodeUrl)
    resolveSources,
    Future<List<VideoSource>?> Function(String episodeUrl)?
    resolveDownloadedSources,
    this.localOnly = false,
    Future<({List<VideoSource> sources, bool done})> Function(
      String episodeUrl,
    )?
    pollSources,
    required Dio dio,
    this.history,
    this.showTitle,
    this.cover,
    this.coverHeaders,
    this.showUrl,
    this.category,
    this.malId,
    this.scrobbleTitle,
    this.tmdbId,
    this.tmdbIsTv = false,
    this.imdbId,
    this.peek = false,
    this.availableCategories = const [],
    this.initialResume = Duration.zero,
    this.initialSource,
    this.onDrmSource,
    Future<List<VideoSource>?> Function(Episode episode)? localDownloadFinder,
    Future<bool> Function()? confirmLocalFallback,
    this.onSourceFailure,
    this.engineFallback,
    this.forceInitialResume = false,
  }) : _resolveSources = resolveSources,
       _resolveDownloadedSources = resolveDownloadedSources,
       _localDownloadFinder = localDownloadFinder,
       _confirmLocalFallback = confirmLocalFallback,
       _pollSources = pollSources,
       _dio = dio,
       _activeCategory = category ?? 'sub',
       super(const PlayerState());

  /// Looks up the finished download of an episode, or null when there is none.
  /// Used only as a last resort after every online option has failed.
  /// Not final: on Windows a playback that floated in the mini player and is
  /// opened full again points this at the new player page (see
  /// [rebindScreenCallbacks]).
  Future<List<VideoSource>?> Function(Episode episode)? _localDownloadFinder;

  /// Asks the viewer before switching to the download (setting "ask").
  Future<bool> Function()? _confirmLocalFallback;

  /// Windows: the floating mini player hands this same playback back to a
  /// new player page. The page-owned questions (DRM hand-off, "play the
  /// download instead?") must then talk to that new page, not to the one
  /// that closed when the video floated. Phone never calls this.
  void rebindScreenCallbacks({
    void Function(VideoSource drm)? onDrmSource,
    Future<List<VideoSource>?> Function(Episode episode)? localDownloadFinder,
    Future<bool> Function()? confirmLocalFallback,
  }) {
    this.onDrmSource = onDrmSource;
    _localDownloadFinder = localDownloadFinder;
    _confirmLocalFallback = confirmLocalFallback;
  }

  /// One attempt per episode open, so a failing local file can never bounce
  /// back to the network and loop.
  bool _triedLocalFallback = false;

  final String sourceId;
  // Mutable: switching Sub/Dub on a provider that separates the two by episode
  // DATA (not a /sub//dub/ URL segment) re-fetches the other category's episode
  // list and swaps it in (see [switchCategory]).
  List<Episode> episodes;
  final ResumeStore resume;
  final Future<List<VideoSource>> Function(String episodeUrl) _resolveSources;

  final Future<List<VideoSource>?> Function(String episodeUrl)?
  _resolveDownloadedSources;

  /// True only for the Downloads screen, where a missing local file is an
  /// error rather than a request to find an online substitute.
  final bool localOnly;

  /// Reads the links that have arrived since [_resolveSources] returned.
  /// Optional — null keeps the previous behaviour exactly (one batch, no poll).
  ///
  /// The fast resolve returns on the first usable link so playback starts
  /// quickly, and the rest keep resolving natively instead of being cancelled.
  /// This picks those up so the Sources sheet ends up complete without the
  /// player having waited for them. `done` reports that no more are coming.
  final Future<({List<VideoSource> sources, bool done})> Function(
    String episodeUrl,
  )?
  _pollSources;
  final Dio _dio;

  // Optional show-context for writing the Continue Watching history feed.
  final WatchHistory? history;
  final String? showTitle;
  final String? cover;
  final Map<String, String>? coverHeaders;
  final String? showUrl;

  /// MyAnimeList id for the show (anime), when known. Drives AniList
  /// auto-scrobble: each episode is pushed once it crosses 92%.
  final int? malId;

  /// Anime title used to resolve the AniList entry when [malId] is absent (old
  /// provider / AllAnime). Non-null only for anime — gates scrobbling.
  final String? scrobbleTitle;

  /// TMDB id (movies/series) for Simkl tracking; [tmdbIsTv] selects namespace.
  final int? tmdbId;
  final bool tmdbIsTv;

  /// Opened as a look-ahead (or look-back) rather than as the current place:
  /// nothing is persisted. Guards [_persist], which is the one funnel for the
  /// resume mark, the Continue Watching entry AND the tracker scrobble, plus
  /// [_markWatching] so a peek can't flip the title to "watching" either.
  final bool peek;

  /// IMDb id (movies/series) for Simkl tracking when no TMDB id is exposed.
  final String? imdbId;

  /// Episode indices already scrobbled this session (fire once per episode).
  final Set<int> _scrobbled = {};
  SimklPlaybackSession? _simklPlayback;
  bool _simklOpening = true;

  /// Called instead of opening a source in mpv when that source is DRM-encrypted
  /// (clearkey CENC/DASH). mpv can't decrypt DRM, so the host screen hands off to
  /// the ExoPlayer-backed [DrmPlayerScreen]. Null on screens with no handoff
  /// (e.g. watch-together), where a DRM source just fails as before.
  /// Not final only so [rebindScreenCallbacks] can repoint it (Windows).
  void Function(VideoSource drm)? onDrmSource;
  final Future<bool> Function(VideoSource source, Duration position)?
  onSourceFailure;
  final PlayerEngineFallback? engineFallback;
  bool forceInitialResume;

  /// The category (sub/dub) the session launched in. The LIVE category (which
  /// the user can flip mid-session) is [_activeCategory] — `category` is just
  /// the launch value.
  final String? category;

  /// Sub/Dub categories this title offers (e.g. `['sub','dub']`). When length
  /// <= 1 the player treats the source as single-category (no Version switch).
  /// AllAnime sub/dub are DIFFERENT streams — switching re-resolves the OTHER
  /// category's URL for the current episode (see [_episodeUrl]).
  final List<String> availableCategories;

  /// Fallback resume position from the launch site — the saved position of the
  /// Continue Watching entry the user tapped. Applied only on the first open
  /// and only when the [ResumeStore] lookup MISSES, which happens when a
  /// provider hands back a different opaque episode `data` id than the one we
  /// saved (so the per-episode key no longer matches and we'd start from 0
  /// despite knowing exactly where the user left off). Zeroed after use so
  /// later source/quality switches keep the live position instead.
  Duration initialResume;

  /// A mirror the user picked on the episode list, to open instead of the
  /// adaptive default. Cleared after the first open, so later episodes and
  /// source switches behave normally.
  ///
  /// Held as the source itself rather than a saved label. The label round-trip
  /// isn't reliable here: the player re-resolves after the pick, the fast path
  /// returns as soon as it has one usable link, and a mirror that was in the
  /// picker can be missing from that second list. The exact match then fails
  /// and [_preferredSource]'s language fallback quietly opens a different
  /// server — picking vidplay and landing on vidstream.
  VideoSource? initialSource;

  /// Watch Together: `none` for all normal playback (the hooks below are inert).
  RoomRole roomRole = RoomRole.none;

  /// Host-mode only: notified on local play/pause/seek/episode so the room can
  /// broadcast. Null (and never set) outside a room — zero effect on normal use.
  void Function(String event, Duration pos)? onLocalPlayback;

  /// The currently-playing category. Re-resolving sources rewrites the
  /// episode URL's `/sub/` ↔ `/dub/` segment to this. Persisted per-title.
  String _activeCategory;

  // Only unused preparation is shared; every session owns and disposes its core.
  late final Player player = sl<MpvPlayerPool>().acquire(
    libass: sl<PlaybackPrefs>().styledSubtitles,
  );
  final PlayerLifecycleGate _lifecycle = PlayerLifecycleGate();
  Future<void>? _nativeTeardown;

  /// Completes after this cubit's native player has been disposed.
  Future<void> get nativeTeardown => _nativeTeardown ?? Future<void>.value();
  late final VideoController videoController = VideoController(
    player,
    configuration: VideoControllerConfiguration(
      // Pin hardware decoding (media_kit's default, made explicit) — smoother
      // high-res playback + less battery/heat. media_kit auto-falls back to
      // software decode if the device can't hardware-decode a codec.
      enableHardwareAcceleration: true,
      // Apple and Windows — see [_configHwdec]. Null on Android, which keeps
      // media_kit's own default (and its emulator fallback) exactly as before.
      hwdec: _configHwdec(),
      // Attach the Android render surface only once the video's dimensions are
      // known, so it isn't created then resized on the first frame — kills the
      // black-frame/resize hitch at playback start.
      androidAttachSurfaceAfterVideoParameters: true,
      // Render video through the older SurfaceTexture path instead of the newer
      // SurfaceProducer (the media_kit default). SurfaceProducer paces frames on
      // Flutter's own vsync loop, which pins the panel at the UI's max refresh
      // (120Hz) all through playback — the "fps lock" regression vs 1.8.0, which
      // predated SurfaceProducer. SurfaceTexture is producer-paced (mpv's real
      // frame timing), so the panel follows the video's fps again like 1.8.0.
      enableAndroidSurfaceProducer: false,
      // Route video enhancement (GLSL upscaling) through mpv's gpu-next renderer,
      // which maps to gpu-api=vulkan,opengl — far more efficient for shaders than
      // the default gpu (OpenGL) path, so upscaling stays smooth. ONLY when
      // enhancement is on (opt-in), so default playback is byte-identical. This
      // is creation-time (mpv can't switch vo live), so it's read here per open.
      vo: _resolveVideoOutput(),
      // No width/height: the TV-only 720p output cap is gone, and Windows
      // keeps full-resolution output (null) as it always did.
    ),
  );

  /// Bumped whenever the subtitle style changes (or a source opens). The player
  /// screen listens to rebuild the Video's [SubtitleViewConfiguration] — media_kit
  /// renders text subs via a Flutter overlay, so styling lives there, NOT in
  /// mpv's sub-* properties.
  final ValueNotifier<int> subtitleStyleRev = ValueNotifier<int>(0);

  /// Brief user-facing status (e.g. "Switching server…") the player screen
  /// shows as a transient toast. Auto-clears after a couple of seconds.
  final ValueNotifier<String?> toast = ValueNotifier<String?>(null);
  Timer? _toastTimer;
  void _toast(String msg, {Duration duration = const Duration(seconds: 2)}) {
    toast.value = msg;
    _toastTimer?.cancel();
    _toastTimer = Timer(duration, () => toast.value = null);
  }

  /// One-shot mpv tuning, started on first access and awaited before every
  /// [_open]. Must complete BEFORE `player.open` or its demuxer options (e.g.
  /// the HLS fake-extension relaxation) don't apply to the file being opened.
  late final Future<void> _mpvConfigured = _configureMpv();

  VideoSource?
  _hlsMaster; // the HLS master among `sources` that the quality menu expands

  final List<StreamSubscription> _subs = [];
  Duration _lastPos = Duration.zero;
  Duration _lastDur = Duration.zero;
  bool _playing = true;
  int _resumePauseEpoch = 0;
  // The resume position we still need to reach. Set when a resume mark is
  // applied on open and cleared once playback actually reaches it. While set, a
  // re-open (e.g. the default-quality switch that fires right after resume, when
  // _lastPos has only crept to ~1s) must keep targeting it instead of dropping
  // back to the couple of seconds buffered so far — otherwise resume is lost.
  Duration _pendingResume = Duration.zero;
  // Glitch guard: the last ACCEPTED position + its wall-clock, so we can reject
  // a spurious forward jump (some remote MP4s emit a garbage position mid-seek;
  // saving it corrupts the mark and makes the title un-resumable). Plus the time
  // of the last USER seek, which is a legitimate jump we must not reject.
  Duration _goodPos = Duration.zero;
  int _goodPosMs = 0;
  int _userSeekMs = 0;
  int _lastResumeSeekMs = 0; // throttle for the resume re-seek (anti-thrash)
  int _lastHistoryMs = 0; // throttle: last wall-clock ms we wrote progress
  int _gen = 0; // bumped per open; async continuations bail if superseded
  /// Live progressive subscription ([_openProgressive]), so leaving the player
  /// or moving episodes drops late sweep events at the source. Null whenever
  /// no progressive Play is in flight.
  StreamIterator<ProgressiveResolve>? _progressive;
  final Set<String> _tried = {}; // source URLs already attempted this episode

  /// How many times this episode has given up on a SOURCE (not a mirror) and
  /// swept for another. Each hop is a real scrape, so it is bounded: a library
  /// where nothing plays should say so rather than walk thirty sources one
  /// dead link at a time. Reset per episode.
  int _sourceHops = 0;
  static const int _maxSourceHops = 3;
  bool _recovering = false;
  // True once the current source has actually produced playback (position
  // advanced). libmpv emits transient "connection"/"failed to open" warnings
  // mid-stream (HLS segment blips, a failed subtitle track) even while video +
  // audio play fine — once a source is playing we must NOT treat those as a
  // reason to cycle sources (which spuriously showed "No source could be
  // played" over working playback and broke the watch-progress scrobble).
  bool _startedThisSource = false;

  /// True while the open source is a local file (download). Read by
  /// [_tryNextSource]; set on every [_open].
  bool _openedLocalFile = false;
  bool _softwareDecodeRetried = false;
  bool _softwareDecodeRetryInProgress = false;
  int? _softwareDecodeRetryGeneration;
  String? _softwareDecodeRetryError;
  bool _softwareDecoderFallbackActive = false;

  /// Windows only (plan item R3): true once this episode has asked its source
  /// for fresh links after an expired-looking failure. Once per episode, so a
  /// source that keeps handing out dead links can never loop. Reset with
  /// [_tried] when a new episode (or cut) opens.
  bool _freshLinksTried = false;

  /// Windows only: the last few mpv error log lines for the link being opened.
  /// media_kit only forwards some of mpv's errors to the error stream (an HTTP
  /// 403 usually arrives only as an ffmpeg log line), so [_onPlaybackError]
  /// reads these to tell an expired link from other failures. Cleared on every
  /// open.
  final List<String> _desktopErrorLog = [];

  /// Windows only (plan item P5): the open generation whose end-of-video
  /// resume mark was already reset, so the duration listener and
  /// [_verifyResume] never reset (or seek) twice for the same open.
  int? _endMarkResetGen;

  /// Windows only (plan item P5): the saved resume mark the latest open read
  /// from the resume store, or zero when that open came from a server or
  /// quality switch (which reopens at the live position). Only this mark may
  /// be reset by the end-of-video rule, so a switch during the credits keeps
  /// its place instead of restarting the episode.
  Duration _desktopSavedMark = Duration.zero;

  /// True once ANY source has actually produced picture in this player
  /// session, unlike [_startedThisSource] which resets on every source switch.
  ///
  /// Read by [PlayerScreen] to tell the two failures apart: nothing ever
  /// played (the episode is a dead end — hand the viewer back to Detail with
  /// an answer) versus playback died partway (they are watching something;
  /// keep them here with the in-place error and Retry).
  bool _everStarted = false;
  bool get everStarted => _everStarted;

  // Mid-playback stalls never switch sources (CloudStream-like: buffering just
  // buffers, the user picks). Only the never-started backstop below fails over,
  // so one dead link on open doesn't strand playback.
  /// Alternate audio tracks parsed out of the master we trimmed, so the player
  /// can attach one on demand instead of mpv probing every one up front.
  List<HlsAudioRendition> _audioRenditions = const [];

  /// The one rendition written into the trimmed master — mpv already lists it,
  /// so it must not also appear as an attachable track.
  String? _keptAudioUri;

  /// Fetches [s]'s master playlist and, when it names 3+ alternate audio
  /// tracks, writes a copy carrying just the wanted one. Returns the local
  /// path, or null to open [s] exactly as before (fewer tracks, fetch failed,
  /// not a master — every path that isn't a clear win).
  Future<String?> _trimMasterAudio(VideoSource s) async {
    try {
      final resp = await _dio.getUri<String>(
        Uri.parse(s.url),
        options: Options(
          responseType: ResponseType.plain,
          // Windows: same Cloudflare cookie headers mpv gets (plan item R1);
          // other platforms get s.headers unchanged.
          headers: desktopStreamHeaders(s.url, s.headers),
          receiveTimeout: const Duration(seconds: 8),
          validateStatus: (c) => c != null && c < 500,
        ),
      );
      final body = resp.data ?? '';
      if (!body.trimLeft().startsWith('#EXTM3U')) return null;
      final auds = parseHlsAudioRenditions(body, s.url);
      if (auds.length < 3) return null;
      _audioRenditions = auds;
      // Keep the language this title was last watched in, so the common case
      // needs no second fetch. Otherwise the playlist's own DEFAULT, which is
      // what every other player starts on.
      final url = showUrl;
      final want = (url != null && url.isNotEmpty)
          ? sl<TitlePrefsStore>().audioTrack(sourceId, url)?.toLowerCase()
          : null;
      HlsAudioRendition? pick;
      if (want != null && want.isNotEmpty) {
        final w = _wantedAudio(want);
        for (final byName in [true, false]) {
          for (final a in auds) {
            final hit = byName
                ? w.title.isNotEmpty && a.name.toLowerCase() == w.title
                : w.lang.isNotEmpty && a.lang.toLowerCase() == w.lang;
            if (hit) {
              pick = a;
              break;
            }
          }
          if (pick != null) break;
        }
      }
      pick ??= auds.firstWhere((a) => a.isDefault, orElse: () => auds.first);
      final text = buildTrimmedMaster(body, s.url, pick.uri);
      if (text == null) return null;
      _keptAudioUri = pick.uri;
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}/zg_master_${s.url.hashCode}.m3u8');
      await f.writeAsString(text);
      debugPrint(
        '[audio] ${auds.length} tracks in master, opening with '
        '${pick.lang.isEmpty ? pick.name : pick.lang} only',
      );
      return f.path;
    } catch (e) {
      debugPrint('[audio] master trim skipped, opening as-is: $e');
      return null;
    }
  }

  // Streams served by a local proxy (127.0.0.1 — Aniyomi's Cloudflare video
  // proxy) buffer on seek while the proxy re-fetches segments; that's expected,
  // not a dead source.
  bool _isProxiedStream = false;
  // Start watchdog for a DIRECT Aniyomi source: a Cloudflare-walled stream fails
  // to start without emitting a clean mpv error (it just hangs), so the normal
  // error-based failover never fires. If a direct Aniyomi source hasn't started
  // within ~10s we fail over — pickDefault then auto-selects the higher-ranked
  // "· proxy" version of the same quality. Aniyomi-only + direct-only, so
  // CloudStream / JS / torrent sources are completely unaffected.
  Timer? _startTimer;
  // Never-started watchdog (all sources): a dead playlist mpv retries without
  // erroring, so without this nothing ever fires and the spinner sits forever.
  // 30s (generous: normal starts take seconds), cancelled by the first frame.
  Timer? _neverStartedTimer;
  // Windows only: the no-picture-no-sound watch of the link being opened
  // (see [_armDesktopSilentWatch]). Null elsewhere and once it has decided.
  Timer? _desktopSilentTimer;
  // Windows only: mpv error lines printed while that watch runs, for its log
  // line. Bounded, cleared on every open.
  final List<String> _desktopSilentErrors = [];
  // Windows only: the dead-video-host state of the link being opened (see
  // [DesktopDeadHostWatch]): awaiting its first picture or sound, its open
  // time (host errors in the settle window after it belong to the previous
  // link, in both the log and the error-stream path) and a logged host error.
  final DesktopDeadHostWatch _desktopDeadHost = DesktopDeadHostWatch();

  /// Windows only: true from the moment the no-picture-no-sound watch is
  /// armed for a link until the link shows a picture or sound (or the watch
  /// span ends). While true, resume progress is not saved (see
  /// [shouldSaveDesktopResume]) and a "video host can't be reached" error
  /// fails over at once. False elsewhere.
  bool get _desktopAwaitingDecode => _desktopDeadHost.awaitingDecode;
  // Fired once per session: mark the anime CURRENT on AniList as soon as
  // playback starts (so "started watching" shows immediately, not only after
  // an episode crosses the 92% scrobble threshold).
  bool _markedWatching = false;
  bool _defaultRateApplied = false; // default speed applied once per session
  bool _libassNoticeShown =
      false; // libass "disable if no subs" hint shown once
  Timer? _discordPauseTimer;
  bool _discordPaused = false;

  Episode get currentEpisode => episodes[state.currentIndex];

  /// The provider actually playing, not the session id: a Z Mode session's
  /// own id is just 'zm', so read the resolver's winner for the current
  /// episode and fall back to [sourceId] when nothing resolved yet.
  String get playingSourceId {
    try {
      if (sl.isRegistered<PlaybackResolver>()) {
        final winner = sl<PlaybackResolver>().resolvedSourceId(
          _episodeUrl(currentEpisode),
          category: _activeCategory,
        );
        if (winner != null && winner.isNotEmpty) return winner;
      }
    } catch (_) {}
    return sourceId;
  }

  /// Stable per-show key for resume (the show URL, falling back to sourceId) so
  /// episodes with the same id across different shows don't collide.
  String get _showKey => showUrl ?? sourceId;

  /// The episode URL to resolve sources from, rewritten to the active
  /// category. Sub/Dub are separate AllAnime streams encoded in the URL
  /// (`allanime://<id>/sub/<n>` vs `.../dub/<n>`), so switching language means
  /// resolving the OTHER category's URL. Only rewrites when the title offers
  /// more than one category AND the URL carries a `/sub/` or `/dub/` segment
  /// (NetMirror etc. have no such segment → unchanged).
  String _episodeUrl(Episode ep) {
    if (availableCategories.length > 1 &&
        RegExp(r'/(sub|dub)/').hasMatch(ep.url)) {
      return ep.url.replaceFirst(RegExp(r'/(sub|dub)/'), '/$_activeCategory/');
    }
    return ep.url;
  }

  // ── Sub/Dub (category) switching — the player owns this now (not Detail) ──

  /// Categories this title offers (drives the player's "Version" section).
  List<String> get categories => availableCategories;

  /// The currently-active category ('sub'/'dub').
  String get activeCategory => _activeCategory;

  /// Switch the whole session to [cat] (sub ↔ dub). No-op when unchanged or
  /// not offered. Re-resolves the CURRENT episode in the new language while
  /// preserving the live position and current index, persists the per-title
  /// choice, and keeps the rest of the session (incl. playNext) + history in
  /// [cat].
  Future<void> switchCategory(String cat) async {
    if (cat == _activeCategory || !availableCategories.contains(cat)) return;
    _activeCategory = cat;
    await sl<TitlePrefsStore>().setCategory(sourceId, showUrl ?? '', cat);

    // Re-resolve the current episode in the new language — like openEpisode but
    // keeping currentIndex and the live position.
    final gen = ++_gen;
    // A different cut is a different resolve: late events from the old one
    // must not merge into the new list.
    await _cancelProgressive();
    final keepPos = _lastPos;
    _tried.clear();
    _stopDesktopLatePoll(); // Windows R5: the old open's poll ends here
    _freshLinksTried = false; // Windows R3: one fresh-links try per episode / cut
    _sourceHops = 0; // a different cut is a fresh set of sources
    _recovering = false;
    emit(
      state.copyWith(
        error: () => null,
        loadingSources: true,
        sources: const [],
        active: () => null,
      ),
    );
    try {
      // Resolve the episode URL for the new language. For providers that encode
      // sub/dub in the URL (e.g. AllAnime `.../sub/1`) the rewrite below is
      // enough. Providers that keep SEPARATE episode lists per language (e.g.
      // CloudStream AniKoto — different opaque `data` per episode) leave the URL
      // unchanged; for those, re-fetch the other category's episode list and use
      // the matching episode's data, otherwise dub would just replay the sub.
      var epUrl = _episodeUrl(currentEpisode);
      if (epUrl == currentEpisode.url && (showUrl?.isNotEmpty ?? false)) {
        final catEps = await sl<CatalogueRepository>().episodes(
          showUrl!,
          sourceId: sourceId,
          category: cat,
        );
        if (gen != _gen) return;
        if (state.currentIndex < catEps.length) {
          episodes = catEps;
          epUrl = catEps[state.currentIndex].url;
        }
      }
      final resolved = await _resolveNoted(epUrl);
      if (gen != _gen) return;
      emit(state.copyWith(sources: resolved, loadingSources: false));
      _buildQualityMenu(gen);
      // prefer: the cut we just switched TO. Without it this takes the
      // default (sub), so asking for dub on a source that returns BOTH cuts in
      // one list hands back a sub stream. Harmless where a list carries one
      // cut — that kind simply has no matches and the whole pool is used, as
      // before — but the Aniyomi path now produces exactly such mixed lists.
      final pick = pickDefault(
        resolved,
        prefer: cat == 'dub' ? AudioKind.dub : AudioKind.sub,
        preferQuality: _preferredQuality(),
      );
      if (pick == null) {
        emit(
          state.copyWith(error: () => 'No playable sources for this episode.'),
        );
        return;
      }
      await _open(pick, seekTo: keepPos, gen: gen);
      _applyDefaultQuality();
      // Same collection after a Sub/Dub switch — it resolves a different
      // episode URL, so its sheet would otherwise be short of servers too.
      unawaited(_pollForMoreSources(epUrl));
    } catch (e) {
      if (gen != _gen) return;
      emit(
        state.copyWith(
          loadingSources: false,
          error: () => 'Could not load sources: $e',
        ),
      );
    }
  }

  /// Picks up the mirrors that finished resolving after playback started, and
  /// adds them to the Sources list.
  ///
  /// Strictly additive and side-effect free: it never touches [state.active],
  /// never re-picks a default and never reopens anything, so it cannot disturb
  /// what is playing. Existing entries are kept as the SAME objects — the sheet
  /// marks the playing row by value equality against `state.active`, and
  /// rebuilding those could drop the tick off it.
  ///
  /// Staleness is judged by EPISODE rather than a generation counter: this runs
  /// for seconds while `_gen` legitimately advances for unrelated reasons (a
  /// re-open, a quality switch), and keying on that threw away good results.
  /// An episode or Sub/Dub switch changes the URL, which does stop it.
  Future<void> _pollForMoreSources(String epUrl) async {
    // Windows (plan item R5): its own version of this poll, with a fallback
    // poller and stop rules. Phone and TV carry on below, unchanged.
    if (desktopLateMirrorsEnabled) return _pollDesktopLateMirrors(epUrl);
    final poll = _pollSources;
    if (poll == null) return;
    // Back off quickly for the usual case, then keep checking CloudStream's
    // bounded 60-second background link session for slow mirrors. These are
    // reads of the existing session, not new source searches. Other providers
    // report done on the first poll and stop here.
    const delays = [
      Duration(milliseconds: 900),
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 3),
      Duration(seconds: 5),
      Duration(seconds: 8),
      Duration(seconds: 10),
      Duration(seconds: 10),
      Duration(seconds: 10),
      Duration(seconds: 10),
    ];
    for (final d in delays) {
      await Future<void>.delayed(d);
      if (isClosed) return;
      // Still the same episode on screen?
      if (_episodeUrl(currentEpisode) != epUrl) return;
      final existing = state.sources;
      if (existing.isEmpty) return; // reset mid-flight; nothing to add to
      final result = await poll(epUrl);
      if (isClosed || _episodeUrl(currentEpisode) != epUrl) return;
      final seen = existing.map((s) => s.url).toSet();
      final extra = result.sources.where((s) => seen.add(s.url)).toList();
      if (extra.isNotEmpty) {
        emit(state.copyWith(sources: [...state.sources, ...extra]));
      }
      if (result.done) return; // nothing more is coming
    }
  }

  // ── Windows: late mirrors after playback starts (plan item R5) ──────────

  /// Windows: which background late-mirror poll is the live one. Each new
  /// poll takes the next number, and anything that must stop the running
  /// poll (a new episode open, fresh links, closing) moves it on, so an
  /// older poll sees the change and ends without adding anything.
  int _desktopLatePollRun = 0;

  /// Windows: stops the background late-mirror poll, if one is running.
  void _stopDesktopLatePoll() {
    if (desktopLateMirrorsEnabled) _desktopLatePollRun++;
  }

  /// Windows: the poller for late mirrors. The launcher's own one when it
  /// passed one; otherwise (Continue Watching, History, Search and the
  /// other launches that pass none) [_desktopFallbackPoll]. Never for a
  /// Downloads-only session, which has nothing online to collect.
  Future<({List<VideoSource> sources, bool done})> Function(String)?
  get _desktopPoller => desktopLateMirrorPoller(
    isWindows: desktopLateMirrorsEnabled && !localOnly,
    given: _pollSources,
    fallback: sl.isRegistered<CatalogueRepository>()
        ? _desktopFallbackPoll
        : null,
  );

  /// Windows: the same read the show page's player gets
  /// (`CatalogueRepository.polledSources`), which only reads links already
  /// being collected and starts no new search. For a Z Mode episode whose
  /// playing source is no longer known it answers "nothing more" at once,
  /// because asking the resolver then would start a whole new sweep. (Z Mode
  /// reads normally go through [_desktopLateRead] instead; this check is a
  /// second guard in case this poller is ever called for one directly.)
  Future<({List<VideoSource> sources, bool done})> _desktopFallbackPoll(
    String epUrl,
  ) async {
    if (ZmodeIds.isZ(epUrl) &&
        sl.isRegistered<PlaybackResolver>() &&
        sl<PlaybackResolver>().resolvedSourceId(
              epUrl,
              category: _activeCategory,
            ) ==
            null) {
      return (sources: const <VideoSource>[], done: true);
    }
    return sl<CatalogueRepository>().polledSources(epUrl, sourceId: sourceId);
  }

  /// Windows: the read the late-mirror poll and the failure-time check use
  /// for [epUrl] in the Sub/Dub [category], or null when there is none.
  ///
  /// For a Z Mode episode it always reads the resolver's winner for THIS
  /// player's cut directly (`PlaybackResolver.polledWinnerSources`), even
  /// when the launcher passed its own poller. That poller goes through
  /// `CatalogueRepository.polledSources`, which picks the cut the show's
  /// detail was last loaded with; when that differs from the cut playing
  /// here it would start a whole new search of the sites and could add
  /// links of the other cut. The direct read never searches: no winner for
  /// this cut means "nothing more".
  Future<({List<VideoSource> sources, bool done})> Function()?
  _desktopLateRead(String epUrl, String category) {
    final poll = _desktopPoller;
    if (poll == null) return null;
    if (ZmodeIds.isZ(epUrl) && sl.isRegistered<PlaybackResolver>()) {
      return () => sl<PlaybackResolver>().polledWinnerSources(
        epUrl,
        category: category,
      );
    }
    return () => poll(epUrl);
  }

  /// Windows: keeps reading late mirrors for [epUrl] for about 60 s after
  /// playback started (see [pollDesktopLateMirrors]), adding new ones to the
  /// Sources list so a later failure has more to fall back to. Starting a
  /// new one ends the previous one, so two never run side by side.
  Future<void> _pollDesktopLateMirrors(String epUrl) async {
    final category = _activeCategory;
    final read = _desktopLateRead(epUrl, category);
    if (read == null) return;
    final run = ++_desktopLatePollRun;
    final zmode =
        ZmodeIds.isZ(epUrl) && sl.isRegistered<PlaybackResolver>();
    await pollDesktopLateMirrors(
      poll: read,
      isCurrent: () =>
          !isClosed &&
          run == _desktopLatePollRun &&
          category == _activeCategory &&
          episodes.isNotEmpty &&
          state.currentIndex < episodes.length &&
          _episodeUrl(currentEpisode) == epUrl,
      currentSources: () => state.sources,
      add: (extra) => emit(state.copyWith(sources: [...state.sources, ...extra])),
      // Z Mode: only while the resolver still knows which source is playing
      // (it forgets it while the player moves to another source).
      canPoll: zmode
          ? () =>
                sl<PlaybackResolver>().resolvedSourceId(
                  epUrl,
                  category: category,
                ) !=
                null
          : null,
    );
  }

  /// Merges late-arriving streams for the CURRENT episode into the quality
  /// list, by position, deduplicated by URL. Never touches the playing
  /// stream. No-op when the arrivals belong to a departed episode (generation
  /// guard, same `_gen` as the close path).
  ///
  /// Strictly additive like [_pollForMoreSources]: [state.active] is never
  /// re-picked or reopened, so playback is uninterrupted; the emit only
  /// rebuilds the Sources/quality picker. Staleness is judged by EPISODE
  /// (not `_gen`, which legitimately advances mid-poll on re-opens — same
  /// reason [_pollForMoreSources] keys on the URL), compared via
  /// [_episodeUrl] so a Sub/Dub rewrite still matches the open episode.
  void mergeArrivedStreams(String episodeUrl, List<VideoSource> streams) {
    if (isClosed || episodes.isEmpty) return;
    if (state.currentIndex >= episodes.length) return;
    if (_episodeUrl(currentEpisode) != episodeUrl) return;
    final merged = mergeArrivedSourceLists(state.sources, streams);
    if (_sameUrlOrder(merged, state.sources)) return;
    emit(state.copyWith(sources: merged));
  }

  /// mpv HTTP tuning so remote MP4s (e.g. 4khdhub file hosts) seek/resume
  /// reliably: force-seekable treats them as seekable even when the host omits
  /// Accept-Ranges, and the reconnect options recover the connection that many
  /// hosts drop on a seek (which otherwise restarts playback at 0). HLS already
  /// seeks fine; this is what lets the MP4 mirrors behave like they do in
  /// ExoPlayer-based apps.
  /// Apply runtime settings when returning from the Settings route.
  Future<void> applySavedPlaybackSettings() async {
    // Reconfiguring mpv also applies the default gain. Preserve the user's
    // current volume/mute when returning from settings instead of resetting it.
    final volume = player.state.volume;
    await _configureMpv();
    if (_desktopVolume) {
      // Windows: re-apply the user's level on top of the (maybe changed)
      // boost, so a new boost from Settings takes effect right away.
      await _applyUserVolume();
    } else {
      await player.setVolume(volume);
    }
    await applySubtitleStyle();
  }

  Future<void> _configureMpv() async {
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty('force-seekable', 'yes');
        await p.setProperty(
          'stream-lavf-o',
          'reconnect=1,reconnect_streamed=1,'
              'reconnect_on_network_error=1,reconnect_delay_max=5',
        );
        // HLS workarounds for anti-leech CDNs (AnimeSalt/AnimixStream, …):
        //  • extension_picky=0 + allowed_extensions=ALL — segments are disguised
        //    with non-media extensions (.js/.css/.woff); FFmpeg 7 otherwise
        //    rejects them by URL extension (segment bytes are still validated).
        //  • http_persistent=0 — these CDNs break FFmpeg's HLS keepalive
        //    ("keepalive request failed … Invalid argument"), which corrupts the
        //    sub-playlist/segment fetches ("parse_playlist error Invalid data").
        //    Forcing a fresh connection per request fixes playback.
        //  • analyzeduration=2000000 (2s) — cap FFmpeg's pre-play stream probe
        //    so the first frame appears sooner. 2s is ample to detect audio+
        //    video on normal streams; raise it if a source ever loses a track.
        await p.setProperty(
          'demuxer-lavf-o',
          'extension_picky=0,allowed_extensions=ALL,http_persistent=0,'
              'analyzeduration=2000000',
        );
        // ── Anti-buffering: prefetch a LARGE read-ahead. ──────────────────
        // mpv's default read-ahead is ~1s, so any CDN/network dip — made worse
        // by http_persistent=0's per-segment reconnects — stalls playback
        // instantly. Buffering ~30–60s ahead absorbs those dips. Playback still
        // starts as soon as there's enough to begin, then keeps filling ahead,
        // so this doesn't slow startup; ~128 MiB forward buffer is fine on phones.
        // Buffer size + length come from the user's preset (Settings → Cache);
        // the 'default' preset returns exactly these numbers (60s / 128MiB /
        // 48MiB), so untouched installs are unchanged. 'low' shrinks them for
        // low-RAM/TV, 'high' enlarges them.
        final bufPrefs = sl<PlaybackPrefs>();
        await p.setProperty('cache', 'yes');
        await p.setProperty('cache-secs', '${bufPrefs.bufferSecs}');
        await p.setProperty('demuxer-readahead-secs', '${bufPrefs.bufferSecs}');
        await p.setProperty('demuxer-max-bytes', bufPrefs.bufferMaxBytes);
        await p.setProperty(
          'demuxer-max-back-bytes',
          bufPrefs.bufferMaxBackBytes,
        );
        // ── A/V stays in sync after a mid-stream stall. ───────────────────────
        // Symptom this fixes: a movie/episode freezes mid-playback (host throttle
        // or a brief dip — not a visible "buffering"), and on recovery the audio
        // runs AHEAD of the picture. Cause: Android's DIRECT mediacodec decoder
        // freezes its last frame on the output surface during the hiccup while
        // the audio track keeps draining, so audio ends up seconds ahead and
        // mpv's default A/V sync (~0.1s/frame) can't claw it back. COPY mode
        // routes frames through mpv's own pipeline, timed against the audio
        // clock, so it drops/resyncs cleanly after a stall — the robustness
        // ExoPlayer/CloudStream get from decoder fallback + shared-clock
        // renderers. Still hardware-decoded; mpv falls back to software per-codec
        // if a device can't hw-decode it.
        // Decoder is user-selectable (Settings → Playback → Video decoder).
        // Default 'hw' → 'mediacodec-copy' (unchanged); 'sw' → software decode
        // for streams the hardware decoder chokes on.
        await p.setProperty('hwdec', sl<PlaybackPrefs>().hwdecValue);
        // Lighten the SOFTWARE (libavcodec) decode path so streams that fall
        // back to CPU — odd scraped codecs, malformed HLS, or the 'Software'
        // decoder setting — stutter less. Inert while hardware-decoding (the
        // usual case), so it only helps the streams that actually struggle:
        // multithread across cores, skip the loop filter on non-key frames
        // (big CPU saving, near-invisible), and allow fast decode shortcuts.
        // Windows: a PC has the CPU to decode properly, and these shortcuts
        // are what made software-decoded anime look smeared and blocky
        // (skipping the deblocking filter on every non-key frame leaves block
        // edges that grow until the next key frame). Software decoding also
        // happens on its own there, whenever the GPU cannot decode a codec
        // (10-bit H.264 is common in anime), so Windows keeps full quality:
        // all cores, the loop filter on, no non-standard fast paths.
        final pcQuality = lavcDecodeOptions(Platform.isWindows);
        for (final entry in pcQuality.entries) {
          await p.setProperty(entry.key, entry.value);
        }
        // On a cache underrun, pause audio+video together and wait until a little
        // is rebuffered before resuming, so they restart in lock-step instead of
        // audio-ahead (mirrors ExoPlayer's buffer-for-playback-after-rebuffer).
        await p.setProperty('cache-pause', 'yes');
        await p.setProperty('cache-pause-wait', '2');
        // ── In-app volume + boost. The gain uses mpv's NATIVE `volume` property
        // (softvol) with volume-max raised to 200 — a real up-to-2× software
        // gain, exactly like Aniyomi. NOT an af filter: media_kit's Android
        // ffmpeg build lacks the `volume` libavfilter, so `af=lavfi=[volume=…]`
        // fails to init and KILLS all audio (the "no sound" bug). ────────────
        await p.setProperty('volume-max', '200');
        await p.setProperty(
          'volume',
          // Windows: the saved 0-100 level scaled by the boost (player-6);
          // elsewhere the boost itself, as before.
          _desktopVolume
              ? _mpvVolumeFor(_userVolume).toString()
              : sl<PlaybackPrefs>().volumeBoost.toString(),
        );
        await p.setProperty('af', _audioFilterChain());
        // Keep voices natural (not chipmunk) when playing above 1× speed.
        await p.setProperty('audio-pitch-correction', 'yes');
        // Real-time GLSL upscaling (Video enhancement). 'off' → clears shaders.
        await _applyShader(p);
        // Named colour profile (brightness/contrast/…). 'natural' → neutral.
        await _applyColorProfile(p);
      } catch (_) {}
      // Make the bundled subtitle fonts available to mpv/libass (which can't
      // read Flutter's asset bundle). Fire-and-forget so it never delays the
      // first open; the font picker just works once it's done.
      unawaited(_setupSubtitleFonts(p));
    }
  }

  /// Apply the saved Anime4K enhancement (upscaling shaders + render tuning) to
  /// mpv (best-effort). Off resets everything to mpv defaults.
  Future<void> _applyShader(NativePlayer p) async {
    final prefs = sl<PlaybackPrefs>();
    final style = prefs.videoShaderStyle;
    final tier = prefs.videoShaderTier;
    try {
      final value = await ShaderPresets.mpvValue(tier, style);
      // Style on but the files are gone (deleted, or a partial download):
      // mpv would log a load failure, so fall back cleanly instead.
      // Windows only: phone keeps its shipped behaviour (see [_onMpvLog]).
      if (Platform.isWindows && style != 'off' && value.isEmpty) {
        await _disableShaders(
          p,
          message:
              'Anime4K files are missing, so it was turned off. '
              'Download them again in Settings.',
        );
        return;
      }
      _shadersActive = value.isNotEmpty;
      await p.setProperty('glsl-shaders', value);
      await _applyRenderQuality(p, on: style != 'off', high: tier == 'high');
    } catch (_) {
      if (Platform.isWindows && style != 'off') await _disableShaders(p);
    }
  }

  /// True while Anime4K shaders are loaded into mpv. Gates [_onMpvLog] so a
  /// render error is only blamed on shaders when shaders are actually on.
  bool _shadersActive = false;

  /// Bumped when Anime4K had to be switched off because mpv could not load,
  /// compile or render the shaders on this GPU. The player screen listens to
  /// tell the user and refresh the enhance control.
  final ValueNotifier<int> shaderFallbackRev = ValueNotifier<int>(0);

  /// Why Anime4K was last switched off (GPU failure or missing files), for
  /// the watch page's snackbar.
  String shaderFallbackMessage =
      "Anime4K couldn't run on this GPU, so it was turned off.";

  /// Anime4K failure watch: an error from mpv's video output while shaders
  /// are loaded means they broke rendering (black video), so drop them.
  /// Windows only: the phone's gpu-next path ships without this watch and
  /// must not start dropping Anime4K on a non-fatal libplacebo message.
  void _onMpvLog(PlayerLog log) {
    // Windows: keep the last few error lines of the link being opened, so an
    // HTTP 403/410 that mpv only logs can still be recognised as an expired
    // link (plan item R3). Bounded, cleared on every open.
    if (Platform.isWindows && log.level == 'error' && !_startedThisSource) {
      _desktopErrorLog.add('${log.prefix}: ${log.text}');
      if (_desktopErrorLog.length > 12) _desktopErrorLog.removeAt(0);
    }
    // Windows: the no-picture-no-sound watch logs mpv's own words when it
    // gives a link up, also those printed after the clock started moving.
    if (Platform.isWindows &&
        log.level == 'error' &&
        _startedThisSource &&
        (_desktopSilentTimer?.isActive ?? false)) {
      _desktopSilentErrors.add('${log.prefix}: ${log.text}');
      if (_desktopSilentErrors.length > 12) _desktopSilentErrors.removeAt(0);
    }
    // Windows: a "video host can't be reached" line that only reached mpv's
    // log (an HTTP 403 / 404 or a failed connection on a segment) while the
    // link has not shown a picture or sound yet. The no-picture-no-sound watch
    // gives the link up once nothing decoded and mpv made no progress for
    // [kDesktopDeadHostGrace]. Lines in the settle window after an open are
    // the previous link's and are ignored (see [DesktopDeadHostWatch]).
    if (Platform.isWindows &&
        log.level == 'error' &&
        _desktopAwaitingDecode &&
        !isHarmlessPlaybackError(log.text) &&
        isDesktopHostUnreachableError(log.text)) {
      _desktopDeadHost.noteLoggedError(log.text, DateTime.now());
    }
    if (!Platform.isWindows || !_shadersActive) return;
    if (!isShaderFailureLog(log.prefix, log.level, log.text)) return;
    AppLogger.instance.log('[anime4k] mpv ${log.prefix}: ${log.text}');
    final p = player.platform;
    if (p is NativePlayer) unawaited(_disableShaders(p));
  }

  /// Windows: the video size [_fitWindowsVideoOutput] last handled, so the
  /// same size reported twice is not handled twice.
  (int, int)? _fittedVideoSize;

  /// Windows: true once the render size has been set by hand. From then on
  /// every new video gets its size set too (media_kit keeps a hand-set size
  /// for the next video otherwise).
  bool _renderSizeSet = false;

  /// Windows: the render size [_fitWindowsVideoOutput] chose for the current
  /// video (the screen cap or the video's own size).
  (int, int)? _windowsRenderSize;

  /// Windows: a monitor-change refresh is running (one at a time).
  bool _monitorRefreshBusy = false;

  /// Windows only: keeps the picture going after the window moved to another
  /// monitor (or the DPI / display setup changed), where the picture could
  /// freeze while the sound went on. media_kit's shared D3D11 frame textures
  /// can stop reaching Flutter after such a change, and it only rebuilds them
  /// on a size change, so the render size is nudged by two pixels and set
  /// straight back: a fresh texture and frame mailbox, nothing visible. If
  /// mpv still keeps dropping frames afterwards (its video output not
  /// presenting), a seek in place makes it restart the picture. Called from
  /// [DesktopNative.displayChanges]; phone and TV never call it.
  Future<void> refreshVideoAfterMonitorChange() async {
    if (!Platform.isWindows || isClosed || _monitorRefreshBusy) return;
    if (player.platform is! NativePlayer) return;
    final w = player.state.width;
    final h = player.state.height;
    if (w == null || h == null || w <= 0 || h <= 0) return;
    final target = _windowsRenderSize ?? (w, h);
    final gen = _gen;
    _monitorRefreshBusy = true;
    try {
      final dropsBefore = int.tryParse(await mpvStat('frame-drop-count') ?? '');
      final nudge = monitorRefreshNudgeSize(target);
      AppLogger.instance.log(
        '[video] monitor changed: refreshing video output '
        '${target.$1}x${target.$2}',
      );
      try {
        await videoController.setSize(width: nudge.$1, height: nudge.$2);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (isClosed || gen != _gen) return;
        await videoController.setSize(width: target.$1, height: target.$2);
        // From now on every new video gets its size set too (media_kit keeps
        // a hand-set size for the next video otherwise).
        _renderSizeSet = true;
      } catch (_) {
        /* keep media_kit's own size */
      }
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (isClosed || gen != _gen) return;
      final dropsAfter = int.tryParse(await mpvStat('frame-drop-count') ?? '');
      if (shouldSeekAfterMonitorRefresh(
        dropsBefore: dropsBefore,
        dropsAfter: dropsAfter,
        playing: player.state.playing,
        buffering: player.state.buffering,
      )) {
        AppLogger.instance.log(
          '[video] picture still stuck after monitor change '
          '(drops $dropsBefore -> $dropsAfter): seeking in place',
        );
        await player.seek(_lastPos);
      }
    } catch (_) {
    } finally {
      _monitorRefreshBusy = false;
    }
  }

  /// Windows: the `framedrop` value last set (null: mpv's own, i.e. `vo`).
  String? _framedropMode;

  /// Bumped for every video size handled; a late diagnostics read for an
  /// older video then stays quiet.
  int _videoFitGen = 0;

  /// Windows only. Called when mpv reports a new video size.
  ///  * Above 1440p: render no bigger than the screen ([windowsRenderCap]),
  ///    and, when it is decoded in software, let mpv drop frames already in
  ///    the decoder when it falls behind ([windowsFramedropMode]), so a CPU
  ///    that cannot keep up with a 4K film shows a moving, slightly choppy
  ///    picture instead of falling further and further behind. With a
  ///    hardware decoder mpv's normal dropping stays. Hardware decoding is
  ///    left as it is.
  ///  * 1440p and below: the video's own size and mpv's normal frame
  ///    dropping, exactly as before, so 1080p stays as sharp as it was.
  /// Also writes one line to the app log with the codec, decoder and dropped
  /// frames, so a black or choppy picture can be told apart later.
  Future<void> _fitWindowsVideoOutput() async {
    final w = player.state.width;
    final h = player.state.height;
    if (w == null || h == null || w <= 0 || h <= 0) return;
    if (_fittedVideoSize == (w, h)) return;
    _fittedVideoSize = (w, h);
    final gen = ++_videoFitGen;
    final big = isAbove1440p(w, h);
    var screenW = 0;
    var screenH = 0;
    for (final d in PlatformDispatcher.instance.displays) {
      if (d.size.width > screenW) screenW = d.size.width.round();
      if (d.size.height > screenH) screenH = d.size.height.round();
    }
    final cap = windowsRenderCap(
      videoWidth: w,
      videoHeight: h,
      screenWidth: screenW,
      screenHeight: screenH,
    );
    _windowsRenderSize = cap ?? (w, h);
    try {
      if (cap != null) {
        _renderSizeSet = true;
        await videoController.setSize(width: cap.$1, height: cap.$2);
      } else if (_renderSizeSet) {
        await videoController.setSize(width: w, height: h);
      }
    } catch (_) {
      /* keep media_kit's own size */
    }
    final p = player.platform;
    if (p is! NativePlayer || isClosed) return;
    // Only a big video needs the decoder read; smaller ones always get 'vo'.
    final hwdecNow = big ? await mpvStat('hwdec-current') : null;
    if (isClosed || gen != _videoFitGen) return;
    final mode = windowsFramedropMode(big: big, hwdec: hwdecNow);
    try {
      // Nothing set yet and mpv's own 'vo' wanted: leave mpv alone.
      if (mode != (_framedropMode ?? 'vo')) {
        await p.setProperty('framedrop', mode);
        _framedropMode = mode;
      }
    } catch (_) {}
    if (!big) return;
    final render = cap == null ? '${w}x$h' : '${cap.$1}x${cap.$2}';
    AppLogger.instance.log(
      '[video] big video ${w}x$h screen=${screenW}x$screenH render=$render '
      'hwdec=$hwdecNow framedrop=$mode',
    );
    // Diagnostics only: give the decoder a few seconds, then note how it is
    // doing. Never changes playback.
    unawaited(
      Future<void>.delayed(const Duration(seconds: 8), () async {
        if (isClosed || gen != _videoFitGen) return;
        final codec = await mpvStat('video-codec');
        final hwdec = await mpvStat('hwdec-current');
        final voDrops = await mpvStat('frame-drop-count');
        final decDrops = await mpvStat('decoder-frame-drop-count');
        if (isClosed || gen != _videoFitGen) return;
        AppLogger.instance.log(
          '[video] ${w}x$h codec=$codec hwdec=$hwdec '
          'drops vo=$voDrops decoder=$decDrops',
        );
      }),
    );
  }

  /// Turns Anime4K off (saved, so the next open stays safe), restores mpv's
  /// plain renderer settings and tells the screen. Runs once per failure.
  Future<void> _disableShaders(
    NativePlayer p, {
    String message = "Anime4K couldn't run on this GPU, so it was turned off.",
  }) async {
    _shadersActive = false;
    shaderFallbackMessage = message;
    try {
      await sl<PlaybackPrefs>().setVideoShaderStyle('off');
      await p.setProperty('glsl-shaders', '');
      await _applyRenderQuality(p, on: false, high: false);
    } catch (_) {}
    // The player may have closed (and disposed its notifiers) meanwhile.
    try {
      _toast(message, duration: const Duration(seconds: 4));
      shaderFallbackRev.value++;
    } catch (_) {}
  }

  /// Render-quality mpv tuning that rides on the Anime4K tier. Enabling deband
  /// smooths colour banding in gradients; the High tier also uses spline36/
  /// mitchell scaling. Off restores mpv's default scaler choices.
  Future<void> _applyRenderQuality(
    NativePlayer p, {
    required bool on,
    required bool high,
  }) async {
    await p.setProperty('deband', on ? 'yes' : 'no');
    if (on) {
      await p.setProperty('deband-iterations', '2');
      await p.setProperty('deband-threshold', '48');
    }
    for (final entry in mpvScalerOptions(
      enhancementEnabled: on,
      highQuality: high,
    ).entries) {
      await p.setProperty(entry.key, entry.value);
    }
  }

  /// Change the Anime4K style (off/a/b/c) live and persist it. Note: the
  /// gpu-next renderer is set at player creation, so enabling from 'off'
  /// mid-playback runs the shader on the current renderer until the next open —
  /// the shader itself applies immediately either way.
  Future<void> setShaderStyle(String style) async {
    await sl<PlaybackPrefs>().setVideoShaderStyle(style);
    final p = player.platform;
    if (p is NativePlayer) await _applyShader(p);
    // A failed load already switched it off and said so; don't cover that.
    if (sl<PlaybackPrefs>().videoShaderStyle != style) return;
    _toast('Anime4K Enhancement: ${ShaderPresets.styleById(style).label}');
  }

  /// Change the Anime4K GPU tier (mid/high) live and re-apply the current style.
  Future<void> setShaderTier(String tier) async {
    await sl<PlaybackPrefs>().setVideoShaderTier(tier);
    final p = player.platform;
    if (p is NativePlayer) await _applyShader(p);
  }

  /// Apply the saved colour-adjustment values to mpv's equalizer (best-effort).
  Future<void> _applyColorProfile(NativePlayer p) async {
    try {
      final prefs = sl<PlaybackPrefs>();
      await p.setProperty('brightness', '${prefs.colorBrightness}');
      await p.setProperty('contrast', '${prefs.colorContrast}');
      await p.setProperty('saturation', '${prefs.colorSaturation}');
      await p.setProperty('gamma', '${prefs.colorGamma}');
      await p.setProperty('hue', '${prefs.colorHue}');
    } catch (_) {}
  }

  /// Live preview of one colour value while a slider is dragged — sets the mpv
  /// property WITHOUT persisting (fast, no Hive write per frame).
  Future<void> previewColor(String mpvProp, int value) async {
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty(mpvProp, '$value');
      } catch (_) {}
    }
  }

  /// Commit one colour value: persist the pref + apply it.
  Future<void> setColor(String mpvProp, int value) async {
    final prefs = sl<PlaybackPrefs>();
    switch (mpvProp) {
      case 'brightness':
        await prefs.setColorBrightness(value);
      case 'contrast':
        await prefs.setColorContrast(value);
      case 'saturation':
        await prefs.setColorSaturation(value);
      case 'gamma':
        await prefs.setColorGamma(value);
      case 'hue':
        await prefs.setColorHue(value);
    }
    await previewColor(mpvProp, value);
  }

  /// Apply a quick preset — sets all five values at once.
  Future<void> applyColorPreset(ColorProfile c) async {
    final prefs = sl<PlaybackPrefs>();
    await prefs.setColorBrightness(c.brightness);
    await prefs.setColorContrast(c.contrast);
    await prefs.setColorSaturation(c.saturation);
    await prefs.setColorGamma(c.gamma);
    await prefs.setColorHue(c.hue);
    final p = player.platform;
    if (p is NativePlayer) await _applyColorProfile(p);
  }

  /// Reset all colour values to neutral (0).
  Future<void> resetColor() => applyColorPreset(ColorProfiles.byId('natural'));

  // Extract-once guard (static: shared across player instances this session).
  static bool _subFontsExtracted = false;

  /// Copy the app's bundled .ttf subtitle fonts to a real on-disk folder and
  /// point mpv/libass at it via `sub-fonts-dir`, so `sub-font` (the Subtitle
  /// style picker) can actually resolve them. Best-effort, never throws.
  Future<void> _setupSubtitleFonts(NativePlayer p) async {
    try {
      final dir = await writableAppSubdir('sub_fonts');
      if (!_subFontsExtracted) {
        // Only Inter (UI) + Noto Sans (libass fallback) ship in the APK; the
        // other subtitle fonts are download-on-demand (SubtitleFontService).
        const fontAssets = <String>[
          'assets/fonts/Inter.ttf',
          'assets/fonts/NotoSans-Regular.ttf',
        ];
        for (final a in fontAssets) {
          final out = File('${dir.path}/${a.split('/').last}');
          if (!out.existsSync()) {
            try {
              final data = await rootBundle.load(a);
              await out.writeAsBytes(data.buffer.asUint8List(), flush: true);
            } catch (_) {}
          }
        }
        // Register any already-downloaded fonts so the Flutter overlay can use
        // them right away, and pull the selected one if it isn't cached yet.
        unawaited(SubtitleFontService.instance.registerCached());
        final sel = sl<PlaybackPrefs>().subtitleFont;
        if (sel.isNotEmpty) unawaited(SubtitleFontService.instance.ensure(sel));
        _subFontsExtracted = true;
      }
      // 'auto' → on Android (no fontconfig) libass uses the embedded provider,
      // which scans sub-fonts-dir; the family name in sub-font then matches.
      await p.setProperty('sub-fonts-dir', dir.path);
      await p.setProperty('sub-font-provider', 'auto');
    } catch (_) {}
  }

  void init(int index) {
    // Start mpv tuning now; [_open] awaits it before opening so the options
    // (HLS fake-extension relaxation, reconnect, …) are in effect for the file.
    unawaited(_mpvConfigured);
    _ensureFiller(); // background filler lookup for auto-skip (anime only)
    unawaited(_enrichEpisodeTitles());
    // Windows: show this episode in the media overlay / taskbar buttons.
    _attachDesktopMedia();
    emit(state.copyWith(tracks: player.state.tracks));
    _subs.add(
      player.stream.tracks.listen((t) {
        emit(state.copyWith(tracks: t));
        // Tracks just arrived — restore remembered audio/subtitle. When the
        // stream's track list loads AFTER we've applied an external soft sub,
        // mpv can drift off it (auto-select another track / none), silently
        // overriding the preferred language. If the currently-selected sub is
        // no longer the one we chose, re-arm so _tryApplySubPref re-applies it.
        // Guarded on drift (not on every track change) so re-applying a URI sub
        // — which media_kit does via a fresh `sub-add` — can't loop.
        _reapplyIfDrifted();
        _tryApplyAudioPref();
        _tryApplySubPref();
      }),
    );
    _subs.add(
      player.stream.playing.listen((v) {
        _playing = v;
        if (sourceId == stremioSourceId && !v) _resumePauseEpoch++;
        _syncSimkl();
        if (v) {
          _discordPaused = false;
          _discordPauseTimer?.cancel();
          _pushDiscordWatching();
          return;
        }
        // Seek/buffer briefly reports not-playing. Only freeze Discord after
        // a real pause holds.
        _discordPauseTimer?.cancel();
        _discordPauseTimer = Timer(const Duration(milliseconds: 600), () {
          if (!_playing) {
            _discordPaused = true;
            _pushDiscordWatching();
          }
        });
      }),
    );
    _subs.add(
      player.stream.position.listen((p) {
        final jumped = (p - _lastPos).abs() > const Duration(seconds: 3);
        _lastPos = p;
        // Keep the resume target as a FLOOR for re-opens until we're safely past
        // it (NOT the instant it's touched — a re-open firing right then would
        // otherwise lose the floor and snap back to ~0). 15s past = stable.
        if (_pendingResume > Duration.zero &&
            p > _pendingResume + const Duration(seconds: 15)) {
          _pendingResume = Duration.zero;
        }
        // Force the resume seek to actually STICK. Some remote MP4 hosts briefly
        // report the resume position (mpv's `start` property) then reset to 0
        // and play from the beginning — the seek-on-open silently failed, and a
        // one-shot re-seek can be fooled by that transient reading. So while a
        // resume is still pending and we're playing well short of it, re-issue
        // the seek, paced so each range request has time to land (never
        // thrashing). Cleared automatically once playback gets past the target.
        if (_pendingResume > Duration.zero &&
            _lastDur > Duration.zero &&
            _pendingResume < _lastDur &&
            p + const Duration(seconds: 15) < _pendingResume) {
          final nowS = DateTime.now().millisecondsSinceEpoch;
          if (nowS - _lastResumeSeekMs > 2500) {
            _lastResumeSeekMs = nowS;
            player.seek(_pendingResume);
          }
        }
        // Opt-in auto-skip of the opening / ending. Sits here (not in the player
        // UI) so it still fires with the controls hidden or the screen off.
        _maybeAutoSkip(p);

        // Slow safety net for mid-episode subtitle loss with no tracks event
        // (HLS blip): re-apply at most every 30s while position advances.
        final driftNowMs = DateTime.now().millisecondsSinceEpoch;
        if (driftNowMs - _lastSubDriftCheckMs > 30000) {
          _lastSubDriftCheckMs = driftNowMs;
          _reapplyIfDrifted();
        }

        if (p > Duration.zero) {
          _startedThisSource = true; // source is playing
          _everStarted = true; // ...and something has played at least once
          _startTimer?.cancel();
          _startTimer = null;
          _neverStartedTimer?.cancel();
          _neverStartedTimer = null;
          if (!_markedWatching) {
            _markedWatching = true;
            _markWatching(); // "started watching" → CURRENT on AniList now
          }
        }

        _syncSimkl();

        // Throttled progress capture so Continue Watching fills mid-episode
        // (without waiting for an episode switch / dispose). Cheap: at most one
        // write every ~5s. NOT gated on duration — downloaded HLS (concatenated
        // TS) often reports no duration, and we still want resume to work.
        final now = DateTime.now().millisecondsSinceEpoch;
        if (jumped) _pushDiscordWatching();

        if (now - _lastHistoryMs >= 5000) {
          _lastHistoryMs = now;
          _persist();
        }

        // Seamless binge: resolve the NEXT episode's stream in the background
        // so advancing is instant. Starts 5 minutes before the end (or at 85%
        // if that is sooner) so an outro/credits skip never beats it, but not
        // before a quarter of a short video. Fires at most once per current
        // episode (re-armed when the index changes).
        final idx = state.currentIndex;
        // Windows starts 5 minutes before the end (see
        // [nextEpisodePrefetchAt]); phone and TV keep the 85% mark.
        final prefetchAt = Platform.isWindows
            ? nextEpisodePrefetchAt(_lastDur)
            : _lastDur * 0.85;
        if (_prefetchedNextForIndex != idx &&
            idx + 1 < episodes.length &&
            _lastDur > Duration.zero &&
            p >= prefetchAt) {
          _prefetchedNextForIndex = idx;
          final nextUrl = _episodeUrl(episodes[idx + 1]);
          // The Android-only Stremio torrent prefetch is gone: on Windows a
          // Stremio episode prefetches through SourceRepository like the rest.
          if (sourceId == ZmodeIds.sourceId) {
            // Z Mode used to skip this entirely, because SourceRepository's
            // own prefetch throws for the zm pseudo source — so every episode
            // of a binge paid the full resolve again (7.3s median across 139
            // plays, 20s at p90). The catalogue resolves it the same way Play
            // will, and the winning source is already known here: we are
            // playing from it. Fire-and-forget; a failure just means the next
            // Play does the work itself, exactly as it did before.
            sl<CatalogueRepository>()
                .sources(nextUrl, sourceId: sourceId, fast: true)
                .catchError((_) => <VideoSource>[]);
          } else {
            sl<SourceRepository>().prefetch(nextUrl, sourceId: sourceId);
          }
        }
      }),
    );
    _subs.add(
      player.stream.duration.listen((d) {
        _lastDur = d;
        if (d > Duration.zero) _pushDiscordWatching();
        // The duration arriving is mpv's "ready" signal (its STATE_READY): only
        // now is the stream reliably seekable. A remote MP4 reports duration
        // only after its moov atom loads, and any seek issued before that is
        // clamped to 0 — the "always resumes from 0" bug. So apply the pending
        // resume HERE, the moment seeking is possible. (This is how CloudStream
        // does it — re-seek to the saved position on STATE_READY.)
        // Windows (plan item P5): a mark at, or within 5 s of, the end of a
        // video whose length is now known would only show the last seconds
        // (and then end). Start from 0 and reset the mark instead.
        if (Platform.isWindows &&
            _pendingResume > Duration.zero &&
            _desktopResetEndMark(_pendingResume, d)) {
          // handled: playback restarted at 0, mark reset
        } else if (_pendingResume > Duration.zero && d > Duration.zero) {
          if (_pendingResume >= d) {
            // Mark is at/after the end (corrupted/too-large) — can't resume
            // there; drop it so playback + saving proceed normally.
            _pendingResume = Duration.zero;
          } else if (Platform.isWindows
              ? !resumeSeekLanded(position: _lastPos, target: _pendingResume)
              : _lastPos < _pendingResume) {
            player.seek(_pendingResume);
          }
        }
        // Re-assert the subtitle preference ONCE at STATE_READY. A soft sub
        // applied during the racy open can end up SELECTED but not rendering
        // (mpv added it before the stream finished loading). Re-applying here —
        // the point where a manual pick reliably renders — forces a fresh
        // `sub-add` so the preferred language actually shows. The duplicate mpv
        // track this creates is hidden from the picker (see mediaSubtitleTracks).
        if (d > Duration.zero && !_subReadyReapplied && _wantedSubId != null) {
          _subReadyReapplied = true;
          _subApplied = false;
          _tryApplySubPref();
        }
        // Auto-translate the subtitle once the episode is ready (opt-in).
        if (d > Duration.zero) _maybeAutoTranslate();
        // Fetch accurate OP/ED skip times once the episode length is known.
        if (d > Duration.zero && _skipsForIndex != state.currentIndex) {
          _skipsForIndex = state.currentIndex;
          _fetchSkips(state.currentIndex, d);
        }
      }),
    );
    // Completion is handled by the player screen (it shows the "Up next"
    // countdown card and then advances), so the controller doesn't auto-advance
    // here — avoids double-advancing. We DO use it to force an AniList scrobble
    // (covers HLS streams that report no duration, so the 92% check never fires).
    _subs.add(
      player.stream.completed.listen((done) {
        if (done) {
          _syncSimkl(completed: true);
          _maybeScrobble(force: true);
        }
      }),
    );
    _subs.add(player.stream.error.listen((e) => _onPlaybackError(e)));
    // Windows: Anime4K safety net (mpv reports shader load/compile/render
    // failures only in its log) and fitting the render size and decoder
    // pacing to each new video (see [_fitWindowsVideoOutput]). Phone and TV
    // never listen.
    if (Platform.isWindows) {
      _subs.add(player.stream.log.listen(_onMpvLog));
      _subs.add(player.stream.height.listen((_) => _fitWindowsVideoOutput()));
      // Window moved to another monitor: keep the picture going (see
      // [refreshVideoAfterMonitorChange]).
      _subs.add(
        DesktopNative.displayChanges.listen(
          (_) => unawaited(refreshVideoAfterMonitorChange()),
        ),
      );
    }
    _subs.add(
      player.stream.buffering.listen((buffering) {
        _syncSimkl(buffering: buffering);
      }),
    );
    // A stream that never starts never buffers and may never emit an error
    // (a 403 HLS playlist mpv retries forever), so without a backstop the
    // screen would sit there indefinitely. A source that has produced no frame
    // within the window below is treated as dead and cycles to the next source.
    // (CloudStream has no auto-switch at all — error or stall, the user picks.
    // We keep only this open-time backstop so one dead link doesn't strand
    // playback; mid-playback stalls never switch sources anymore.)
    openEpisode(index);
  }

  // ── Public playback helpers (used by the Netflix-style overlay) ───────────

  /// The latest position seen from the mpv stream. Used by the cast handoff to
  /// start the Cast receiver at the exact position local playback left off.
  Duration get currentPosition => _lastPos;

  /// Chromecast (and similar) progress while local mpv is paused. Updates
  /// resume / Continue Watching on the same path as the position stream.
  void syncExternalProgress(Duration position, Duration duration) {
    if (position <= Duration.zero) return;
    if (duration > Duration.zero) _lastDur = duration;
    final jumped = (position - _lastPos).abs() > const Duration(seconds: 3);
    if (jumped) _markUserSeek(position);
    _lastPos = position;
    if (position > Duration.zero) {
      _startedThisSource = true;
      _everStarted = true;
      // Windows: progress from a cast receiver is real playback, so the
      // "no picture or sound yet" hold on saving resume never applies to it.
      _desktopDeadHost.decoded();
      if (!_markedWatching) {
        _markedWatching = true;
        _markWatching();
      }
    }
    if (jumped) _pushDiscordWatching();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastHistoryMs >= 5000) {
      _lastHistoryMs = now;
      unawaited(_persist());
    }
  }

  void setRate(double r) => player.setRate(r);

  /// Current video-decoder mode ('hw'|'hw+'|'sw'|'auto') — drives the in-player
  /// decoder button label.
  String get decoderMode => sl<PlaybackPrefs>().videoDecoder;

  /// Switch the video decoder AT RUNTIME: mpv re-initialises its decoder in
  /// place, so a stuttering / green / black stream can be fixed WITHOUT leaving
  /// the video. Also persisted as the new default for future opens.
  Future<void> setDecoder(String mode) async {
    await sl<PlaybackPrefs>().setVideoDecoder(mode);
    _softwareDecoderFallbackActive = false;
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty('hwdec', sl<PlaybackPrefs>().hwdecValue);
      } catch (_) {}
    }
  }

  /// Apply a USER-chosen playback speed and persist it — per-title (this
  /// movie/series) AND globally (so new titles start at the same preference).
  /// Best-effort; mirrors [_rememberQuality].
  void setRateRemembered(double r) {
    player.setRate(r);
    final url = showUrl;
    if (url != null && url.isNotEmpty) {
      sl<TitlePrefsStore>().setSpeed(sourceId, url, r);
    }
    sl<PlaybackPrefs>().setDefaultSpeed(r);
  }

  /// True when the local user is a viewer in a Watch Together room (not the
  /// host). When this is the case, local transport actions are suppressed so
  /// the viewer cannot desync from the host's authoritative playback state.
  bool get _isRoomViewer => roomRole == RoomRole.client;

  void togglePlay() {
    if (_isRoomViewer) return;
    final willPlay = !player.state.playing;
    player.playOrPause();
    if (roomRole == RoomRole.host) {
      onLocalPlayback?.call(willPlay ? 'play' : 'pause', _lastPos);
    }
  }

  void seekTo(Duration d) {
    if (_isRoomViewer) return;
    _pendingResume = Duration.zero; // user took control → drop the resume floor
    // An absolute seek replaces any relative target still being built.
    _pendingSeekTarget = null;
    _markUserSeek(d);
    player.seek(d);
    if (roomRole == RoomRole.host) onLocalPlayback?.call('seek', d);
    _pushDesktopMedia(position: d);
  }

  // Windows (player-7): the target of the last [seekBy] and when it was sent.
  // The reported position lags while a stream seeks, so quick repeated
  // presses add to this pending target instead of the stale position.
  Duration? _pendingSeekTarget;
  int _pendingSeekAtMs = 0;

  /// How long a [seekBy] target keeps absorbing further presses.
  static const pendingSeekWindow = Duration(milliseconds: 1000);

  /// Clock for [seekBy]'s pending window; tests swap it for a fake.
  @visibleForTesting
  int Function() seekClock = () => DateTime.now().millisecondsSinceEpoch;

  /// Seek by [delta] (signed), clamped into 0..duration.
  void seekBy(Duration delta) {
    if (_isRoomViewer) return;
    _pendingResume = Duration.zero; // user took control → drop the resume floor
    final now = seekClock();
    // Windows: a press within ~1s of the previous one builds on its target
    // (5 quick taps of +10s = +50s), like YouTube and mpv. Phone unchanged.
    final pending = _pendingSeekTarget;
    final base =
        defaultTargetPlatform == TargetPlatform.windows &&
            pending != null &&
            now - _pendingSeekAtMs < pendingSeekWindow.inMilliseconds
        ? pending
        : _lastPos;
    final target = base + delta;
    final dur = _lastDur;
    final clamped = target < Duration.zero
        ? Duration.zero
        : (dur > Duration.zero && target > dur ? dur : target);
    _markUserSeek(clamped);
    // Remember where this press aimed so the next quick press adds to it.
    _pendingSeekTarget = clamped;
    _pendingSeekAtMs = now;
    player.seek(clamped);
    if (roomRole == RoomRole.host) onLocalPlayback?.call('seek', clamped);
    _pushDesktopMedia(position: clamped);
  }

  /// Record a deliberate user seek to [target]. Besides flagging the jump as
  /// legitimate, it moves the glitch-guard baseline ([_goodPos]) to the seek
  /// target — otherwise a large but valid seek (e.g. scrubbing 9 min ahead)
  /// looks like a garbage forward jump to [_persist] and gets rejected, so the
  /// new position is never saved and resume snaps back to where you were before
  /// the seek.
  void _markUserSeek(Duration target) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _userSeekMs = now;
    _goodPos = target;
    _goodPosMs = now;
  }

  List<AudioKind> get audioKinds => availableKinds(state.sources);
  AudioKind? get activeKind => state.active?.kind;

  // ── Scrub-preview source (Netflix-style thumbnails) ───────────────────────
  /// The media URL a second, hidden player opens to generate scrub previews.
  String? get previewUri => state.active?.url;

  /// HTTP headers needed to fetch [previewUri] (auth/referer for some mirrors).
  Map<String, String>? get previewHeaders => state.active?.headers;

  /// Whether the active media is a local/offline file (vs. an http stream).
  /// Local previews are instant and free; online ones cost a little data.
  bool get isLocalMedia {
    final u = state.active?.url;
    return u != null && !u.startsWith('http');
  }

  /// Switch to the best source of the given audio [k] (Sub/Dub), preserving
  /// the live position.
  Future<void> switchAudio(AudioKind k) async {
    final s = pickDefault(
      state.sources,
      prefer: k,
      preferQuality: _preferredQuality(),
    );
    if (s != null) await switchSource(s);
  }

  // ── Embedded/soft track selection (CloudStream-style picker) ──────────────
  // Tracks populate after a media opens (driven by player.stream.tracks).

  /// Embedded audio tracks for the open media (excludes the synthetic
  /// auto/no entries media_kit always reports).
  List<AudioTrack> get mediaAudioTracks {
    final loaded = state.tracks.audio
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    if (_audioRenditions.isEmpty) return loaded;
    // The languages we kept OUT of the master aren't tracks until they're
    // picked, so list them as uri tracks. Choosing one attaches that single
    // stream (mpv `audio-add`) instead of reopening — the same load-on-demand
    // ExoPlayer does, which is why we can skip 17 of these at open time.
    final have = loaded.map((t) => t.id).toSet();
    return [
      ...loaded,
      for (final r in _audioRenditions)
        if (r.uri != _keptAudioUri && !have.contains(r.uri))
          AudioTrack.uri(r.uri, title: r.name, language: r.lang),
    ];
  }

  /// The second line under an audio track: how many channels, and the codec.
  ///
  /// Two sources for it, because of the trade this player makes. mpv fills
  /// [AudioTrack.channels] and [AudioTrack.codec] only for streams it has
  /// actually opened, and we deliberately hand it one rendition and attach the
  /// rest on demand — that is what took a start from 38s to 5s. So for a
  /// rendition nobody has picked yet, fall back to the CHANNELS attribute the
  /// master playlist already told us, which costs no fetch.
  ///
  /// Null when neither knows, so the row just shows its name.
  String? audioDetail(AudioTrack t) {
    final parts = <String>[
      ?_channelLabel(
        t.channelscount ?? _channelCount(t.channels) ?? _renditionCount(t.id),
      ),
      ?t.codec?.toUpperCase(),
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// The channel count the master playlist declared for [id], for a rendition
  /// mpv has not opened and so knows nothing about.
  int? _renditionCount(String id) {
    for (final r in _audioRenditions) {
      if (r.uri == id) return _channelCount(r.channels);
    }
    return null;
  }

  /// A channel count out of whatever text we were handed.
  ///
  /// mpv answers `demux-channels` with a layout name when it knows one and
  /// with "unknown2" / "unknown6" when it only knows how many there are — so
  /// the digits are the reliable part, and printing the raw value put
  /// "unknown6" on screen. A playlist's CHANNELS is a bare count already.
  static int? _channelCount(String? raw) {
    final v = raw?.trim().toLowerCase();
    if (v == null || v.isEmpty) return null;
    if (v.startsWith('mono')) return 1;
    if (v.startsWith('stereo')) return 2;
    // "5.1" and "7.1" are counts written as a layout; take the leading number
    // of full-range channels and add the low-frequency one.
    final surround = RegExp(r'^(\d+)\.(\d+)').firstMatch(v);
    if (surround != null) {
      return int.parse(surround.group(1)!) + int.parse(surround.group(2)!);
    }
    final digits = RegExp(r'(\d+)').firstMatch(v);
    return digits == null ? null : int.tryParse(digits.group(1)!);
  }

  static String? _channelLabel(int? count) => switch (count) {
    null || 0 => null,
    1 => 'Mono',
    2 => 'Stereo',
    6 => '5.1',
    8 => '7.1',
    _ => '$count ch',
  };

  /// The video renditions mpv found inside the open media, best first.
  ///
  /// This is the fallback for streams our own HLS-master parsing can't read —
  /// notably DASH (`.mpd`), which has no `#EXT-X-STREAM-INF` lines at all, so
  /// [state.qualities] comes back empty and the Quality button hides itself.
  /// mpv demuxes the manifest anyway and reports each rendition as a track, so
  /// asking the player what it found covers whatever it can play, not just the
  /// one format we taught ourselves to parse.
  ///
  /// Only consulted when the HLS list is empty — a stream that already yields
  /// variants keeps the existing path, including its `hls-bitrate` pinning.
  List<VideoTrack> get mediaVideoTracks {
    final seen = <int>{};
    final out = <VideoTrack>[];
    for (final t in state.tracks.video) {
      if (t.id == 'auto' || t.id == 'no') continue;
      final h = t.h ?? 0;
      if (h <= 0) continue; // no resolution to label it with
      if (!seen.add(h)) continue; // one entry per rung
      out.add(t);
    }
    out.sort((a, b) => (b.h ?? 0).compareTo(a.h ?? 0));
    return out;
  }

  /// Switch to one of [mediaVideoTracks]. Unlike [selectQuality] this doesn't
  /// reopen anything — mpv swaps the rendition in place.
  Future<void> selectVideoTrack(VideoTrack t) async {
    _selectedVideoTrack = t;
    try {
      await player.setVideoTrack(t);
    } catch (e) {
      debugPrint('[quality] setVideoTrack failed: $e');
    }
  }

  VideoTrack? _selectedVideoTrack;

  /// The rendition currently on screen — what the Quality sheet should tick.
  ///
  /// Not just the user's last pick: before they've chosen anything mpv has
  /// already auto-selected a rung, and with nothing ticked the sheet looked
  /// like nothing was selected at all. Ask the player first, and fall back to
  /// the frame size it reports, since an auto-selected track comes back as the
  /// synthetic id 'auto' that matches nothing in the list.
  VideoTrack? get selectedVideoTrack {
    final tracks = mediaVideoTracks;
    if (tracks.isEmpty) return null;
    final current = player.state.track.video.id;
    for (final t in tracks) {
      if (t.id == current) return t;
    }
    final h = player.state.height;
    if (h != null && h > 0) {
      for (final t in tracks) {
        if (t.h == h) return t;
      }
    }
    return _selectedVideoTrack;
  }

  /// Embedded subtitle tracks for the open media (excludes auto/no). Also
  /// excludes externally `sub-add`ed tracks — a source soft-sub applied via
  /// SubtitleTrack.uri shows up in mpv's track list with its URL as the id,
  /// which would duplicate the entry already listed under source subtitles
  /// (and pile up on every re-apply). Those are surfaced via [softSubs] instead.
  List<SubtitleTrack> get mediaSubtitleTracks => state.tracks.subtitle
      .where(
        (t) =>
            t.id != 'auto' &&
            t.id != 'no' &&
            !t.id.startsWith('http') &&
            !t.id.startsWith('/') &&
            // Windows: hide mpv's own copy of a saved subtitle.
            !(Platform.isWindows && isDuplicateOfSavedSub(t)),
      )
      .toList();

  /// True when [t] is just the player's own copy of one of [softSubs]: mpv lists
  /// a file added with `sub-add` as a track whose id is a plain number, so the
  /// id checks above cannot recognise it. We passed the saved subtitle's label
  /// and language when adding it, and mpv echoes them back, so a track with the
  /// same title and language is that copy (including the extra one added each
  /// time the subtitle is re-applied at STATE_READY). A genuine embedded track
  /// carries its own language code, so it is not matched.
  @visibleForTesting
  bool isDuplicateOfSavedSub(SubtitleTrack t) => isSavedSubCopy(
    title: t.title,
    language: t.language,
    saved: [for (final s in softSubs) (label: s.label ?? s.lang, lang: s.lang)],
  );

  /// Currently-selected audio track (id == 'auto'/'no' for the synthetic ones).
  AudioTrack get activeAudioTrack => player.state.track.audio;

  /// Currently-selected subtitle track (id == 'no' when subs are off).
  SubtitleTrack get activeSubtitleTrack => player.state.track.subtitle;

  /// How a remembered audio track is written down: `language|title`.
  ///
  /// It used to be the language alone, which cannot tell two tracks apart
  /// when they share one — a file with "English TrueHD Atmos 7.1" and
  /// "English Dolby Digital 5.1" saved "en" for both, and reopening it
  /// restored whichever came first rather than the one that was picked.
  ///
  /// Both halves are kept because each fails differently. The title
  /// identifies the exact track but is a release's own wording, so the next
  /// episode may not carry it; the language always matches something but not
  /// necessarily the right thing. Written together, the reader can try the
  /// precise one and fall back to the loose one.
  ///
  /// A key with no bar in it is one of the old language-only ones, and still
  /// reads correctly — see [_wantedAudio].
  static String audioPrefKey(String? language, String? title, String id) {
    final lang = language?.trim() ?? '';
    final name = title?.trim() ?? '';
    return (lang.isEmpty && name.isEmpty) ? id : '$lang|$name';
  }

  /// The two halves of [audioPrefKey], lowercased, for matching.
  static ({String lang, String title}) _wantedAudio(String stored) {
    final bar = stored.indexOf('|');
    if (bar < 0) return (lang: stored.toLowerCase(), title: '');
    return (
      lang: stored.substring(0, bar).trim().toLowerCase(),
      title: stored.substring(bar + 1).trim().toLowerCase(),
    );
  }

  Future<void> setAudioTrack(AudioTrack t) async {
    final generation = _gen;
    _audioApplied = true;
    final url = showUrl;
    final pref = audioPrefKey(t.language, t.title, t.id);
    if (url != null && url.isNotEmpty && pref.isNotEmpty) {
      try {
        await sl<TitlePrefsStore>().setAudioTrack(sourceId, url, pref);
      } catch (_) {
        debugPrint('[player] Could not save audio preference');
      }
    }
    if (isClosed || generation != _gen) return;
    await player.setAudioTrack(t);
  }

  bool _audioApplied = false; // remembered audio track restored this episode

  /// Restore the title's remembered embedded audio track once per episode
  /// (multi-audio files). Retried from the tracks stream as tracks load.
  void _tryApplyAudioPref() {
    if (_audioApplied) return;
    final url = showUrl;
    if (url == null) return;
    final pref = sl<TitlePrefsStore>().audioTrack(sourceId, url);
    if (pref == null) {
      _audioApplied = true;
      return;
    }
    final want = _wantedAudio(pref);
    // The exact track first. Only if this release does not carry that title
    // does the language decide, which is all the old keys ever had.
    for (final byTitle in [true, false]) {
      for (final t in mediaAudioTracks) {
        final hit = byTitle
            ? want.title.isNotEmpty &&
                  (t.title ?? '').trim().toLowerCase() == want.title
            : want.lang.isNotEmpty &&
                  (t.language ?? '').trim().toLowerCase() == want.lang;
        if (hit) {
          player.setAudioTrack(t);
          _audioApplied = true;
          return;
        }
      }
    }
    // Not loaded yet — retry on the next tracks update.
  }

  bool _manualSubtitleSelection = false;
  int _subtitleChoiceRevision = 0;

  Future<void> _applyManualSubtitle(
    Future<void> Function() apply, {
    String? preference,
    String? trackId,
  }) async {
    final generation = _gen;
    final revision = ++_subtitleChoiceRevision;
    bool current() =>
        !isClosed && generation == _gen && revision == _subtitleChoiceRevision;
    _manualSubtitleSelection = true;
    _subApplied = true;
    try {
      if (preference != null) {
        try {
          await sl<PlaybackPrefs>().setSubtitlePreference(preference);
          await _rememberSubtitleChoice(preference);
        } catch (_) {
          debugPrint('[player] Could not save subtitle preference');
        }
      }
      if (!current()) return;
      if (trackId != null) _wantedSubId = trackId;
      await apply();
      if (current()) _subApplied = true;
    } finally {
      if (current()) _manualSubtitleSelection = false;
    }
  }

  Future<void> setSubtitle(SubtitleTrack t) => _applyManualSubtitle(
    () => player.setSubtitleTrack(t),
    preference:
        (languageOfSource(t.language ?? '') ?? languageOfSource(t.title ?? ''))
            ?.iso1,
    trackId: t.id,
  );

  Future<void> subtitlesOff() => _applyManualSubtitle(
    () => player.setSubtitleTrack(SubtitleTrack.no()),
    preference: 'off',
    trackId: 'no',
  );

  /// Per-title subtitle memory. Peek/incognito never persist.
  Future<void> _rememberSubtitleChoice(String choice) async {
    final url = showUrl;
    if (peek || IncognitoMode.on) return;
    if (url == null || url.isEmpty) return;
    if (!sl.isRegistered<TitlePrefsStore>()) return;
    await sl<TitlePrefsStore>().setSubtitleChoice(sourceId, url, choice);
  }

  /// Whether styled (libass) subtitle rendering is on — read fresh from prefs
  /// so the in-player Audio & subs toggle reflects the current value.
  bool get styledSubtitlesOn => sl<PlaybackPrefs>().styledSubtitles;

  /// Flip styled (libass) subtitles from the in-player sheet. libass is baked
  /// into the Player at construction, so this applies from the next reopen, not
  /// live — the toast says so, so it's never a silent no-op.
  Future<void> toggleStyledSubtitles() async {
    final next = !sl<PlaybackPrefs>().styledSubtitles;
    await sl<PlaybackPrefs>().setStyledSubtitles(next);
    _toast(
      next
          ? 'Styled subtitles (libass): On — reopen this episode to apply'
          : 'Styled subtitles (libass): Off — reopen this episode to apply',
      duration: const Duration(seconds: 4),
    );
  }

  VideoSource? _stremioSubtitleSource;

  Future<void> loadAddonSubtitles({bool retry = false}) async {
    if (sourceId != stremioSourceId ||
        localOnly ||
        isClosed ||
        !sl.isRegistered<StremioManager>() ||
        state.loadingAddonSubtitles ||
        (state.addonSubtitlesChecked && !retry)) {
      return;
    }
    final active = state.active;
    final source = _stremioSubtitleSource;
    if (active == null || source == null) return;
    final generation = _gen;
    final episodeUrl = currentEpisode.url;
    if (!StremioRef.isRef(episodeUrl)) return;
    emit(state.copyWith(loadingAddonSubtitles: true));
    final enriched = await stremioSourceWithSubtitles(
      sl<StremioManager>(),
      StremioRef.parse(episodeUrl),
      source,
    );
    if (isClosed ||
        generation != _gen ||
        currentEpisode.url != episodeUrl ||
        !identical(state.active, active)) {
      return;
    }
    final updated = active.withSubtitles(enriched.subtitles);
    emit(
      state.copyWith(
        active: () => updated,
        sources: [
          for (final item in state.sources)
            identical(item, active) ? updated : item,
        ],
        loadingAddonSubtitles: false,
        addonSubtitlesChecked: true,
      ),
    );
  }

  /// Downloaded episode opened with no subtitle: asks the download manager to
  /// fetch the episode's subtitles from the source it was downloaded from
  /// ([DownloadManager.backfillSubtitles]), and adds the saved tracks to the
  /// running video when they arrive. The video keeps playing where it is; the
  /// viewer's subtitle preference then picks a track as on any open (a manual
  /// choice made meanwhile is kept). Nothing happens offline, for a streamed
  /// video, or once another episode or link was opened.
  Future<void> _backfillLocalSubtitles(int generation) async {
    if (isClosed || !sl.isRegistered<DownloadManager>()) return;
    final active = state.active;
    if (active == null) return;
    if (BootConnectivity.instance.offline.value) return;
    final manager = sl<DownloadManager>();
    final record = manager.recordForFile(active.url);
    if (record == null) return;
    // Judged on the files themselves, not on the track list: a downloaded
    // episode can list a subtitle file that is empty or header-only (no cue),
    // which shows nothing, so it still needs its subtitles fetched.
    if (active.subtitles.isNotEmpty && usableSubtitlesFor(record).isNotEmpty) {
      return;
    }
    final SubtitleBackfillResult result;
    try {
      result = await manager.backfillSubtitles(record.id);
    } catch (_) {
      return; // Optional: the episode plays on without subtitles.
    }
    if (isClosed ||
        generation != _gen ||
        !identical(state.active, active) ||
        result.subtitles.isEmpty) {
      return;
    }
    final updated = active.withSubtitles(
      offlineSubtitleTracks(result.subtitles),
    );
    emit(
      state.copyWith(
        active: () => updated,
        sources: [
          for (final item in state.sources)
            identical(item, active) ? updated : item,
        ],
      ),
    );
    // Re-run the preference now that there are tracks to choose from.
    _subApplied = false;
    _tryApplySubPref();
  }

  /// External "soft" subtitles advertised by the active source.
  List<Subtitle> get softSubs => state.active?.subtitles ?? const [];

  /// Load one of the source's soft-subs by URL.
  bool isSoftSubtitleSelected(Subtitle subtitle, String selectedId) =>
      selectedId == subtitle.url || selectedId == _localSubCache[subtitle.url];

  Future<void> setSoftSub(Subtitle s) => _applyManualSubtitle(
    () => _setRemoteSub(s.url, title: s.label ?? s.lang, language: s.lang),
    preference:
        (languageOfSource(s.lang) ?? languageOfSource(s.label ?? ''))?.iso1,
  );

  /// Load an external subtitle file from disk (picked via file_picker).
  Future<void> setSubtitleFromFile(String path) => _applyManualSubtitle(
    () => player.setSubtitleTrack(SubtitleTrack.uri(path)),
    trackId: path,
  );

  /// url → local temp path for a downloaded soft-sub, so re-applying the same
  /// sub (the tracks-stream re-arm) doesn't re-download it. Cleared per episode.
  final Map<String, String> _localSubCache = {};

  /// Load an EXTERNAL subtitle [url], fetching it ourselves rather than letting
  /// mpv do it.
  ///
  /// mpv's own fetch carries none of the source's headers — no Referer, no
  /// User-Agent, no clearance cookie — so a sub host that checks any of them
  /// answers 403/404 and the track never appears. That is the
  /// `Can not open external file` in the reports, and it is silent: playback
  /// carries on with no subtitles and nothing says why.
  ///
  /// So download it in Dart WITH [VideoSource.headers], write a temp file, and
  /// hand mpv the local path. This used to happen only when styled subtitles
  /// (libass) were on — but that setting is about RENDERING and is off by
  /// default, so the common case was the broken one. Fetching and styling are
  /// unrelated; the track is identical either way.
  ///
  /// Best-effort throughout: an empty body or any error falls back to the plain
  /// remote uri, which is exactly what it did before, and never throws.
  ///
  /// Owns `_wantedSubId` (the LOCAL path when downloaded, else the url) so the
  /// sub-preference watcher matches the applied track's id and can't stomp it —
  /// the same pitfall the translate path handles.
  Future<void> _setRemoteSub(
    String url, {
    String? title,
    String? language,
  }) async {
    final gen = _gen;
    final revision = _subtitleChoiceRevision;
    bool isCurrent() =>
        !isClosed && gen == _gen && revision == _subtitleChoiceRevision;
    // Windows: trail for "why are there no subtitles?" reports: what was
    // asked for, and for a saved file whether it is actually on disk. Names
    // only, no secrets. Scheme check is case-insensitive: "HTTPS://host/sub.vtt"
    // is still a web address that needs the source's headers, not a local file.
    final scheme = Uri.tryParse(url)?.scheme.toLowerCase();
    final isWeb = scheme == 'http' || scheme == 'https';
    if (Platform.isWindows) {
      AppLogger.instance.log(
        '[subtitle] load lang=${language ?? '?'} label=${title ?? '?'} '
        '${isWeb ? 'remote' : 'file exists=${File(url).existsSync()}'}',
      );
    }

    Future<void> loadRemote() async {
      if (!isCurrent()) return;
      await player.setSubtitleTrack(
        SubtitleTrack.uri(url, title: title, language: language),
      );
      if (isCurrent()) _wantedSubId = url;
      AppLogger.instance.log('[subtitle] handed to the player as-is');
    }

    // Windows: a saved subtitle file on this PC: hand mpv the path directly.
    // Fetching it over HTTP first always fails for a local path and only
    // delayed things.
    if (Platform.isWindows && !isWeb) {
      if (!isCurrent()) return;
      await player.setSubtitleTrack(
        SubtitleTrack.uri(url, title: title, language: language),
      );
      if (isCurrent()) _wantedSubId = url;
      AppLogger.instance.log('[subtitle] applied saved file');
      return;
    }

    try {
      var local = _localSubCache[url];
      if (local == null || !File(local).existsSync()) {
        final resp = await _dio.get<List<int>>(
          url,
          options: Options(
            responseType: ResponseType.bytes,
            // Windows: add the subtitle host's saved Cloudflare cookie, if
            // any (plan item R1). Unchanged elsewhere.
            headers: desktopStreamHeaders(url, state.active?.headers),
            validateStatus: (_) => true,
          ),
        );
        if (!isCurrent()) return;
        final bytes = resp.data;
        if (bytes == null || bytes.isEmpty) {
          await loadRemote(); // fetch failed → best-effort remote
          return;
        }
        final dir = await getTemporaryDirectory();
        if (!isCurrent()) return;
        // Keep the real extension so mpv picks the matching subtitle reader.
        final out = File('${dir.path}/softsub_${url.hashCode}${_subExt(url)}');
        await out.writeAsBytes(bytes, flush: true);
        if (!isCurrent()) return;
        local = out.path;
        _localSubCache[url] = local;
      }
      if (!isCurrent()) return;
      await player.setSubtitleTrack(
        SubtitleTrack.uri(local, title: title, language: language),
      );
      if (isCurrent()) _wantedSubId = local;
      AppLogger.instance.log('[subtitle] fetched and applied from a temp copy');
    } catch (e) {
      AppLogger.instance.log(
        '[subtitle] fetch failed (${e.runtimeType}); falling back to the plain path',
      );
      // A request can complete after close() disposed the native player. Do
      // not turn that cancellation into a second, late native call.
      if (!isCurrent()) return;
      // Don't stay "applied" on failure: leave the retry open so a later
      // tracks event or the drift poll can re-apply instead of going subless.
      _subApplied = false;
      await loadRemote(); // best-effort remote fallback while still active
      if (isCurrent() && player.state.track.subtitle.id == url) {
        _subApplied = true;
      }
    }
  }

  /// Subtitle file extension from a URL (default .srt), so the temp file keeps
  /// .ass/.vtt/.ssa and mpv selects the matching subtitle demuxer.
  String _subExt(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    for (final e in const ['.ass', '.ssa', '.vtt', '.srt', '.sub']) {
      if (path.endsWith(e)) return e;
    }
    return '.srt';
  }

  /// True when the active subtitle is an external one we can fetch + translate
  /// (a source soft-sub or a loaded file — not an embedded/off/translated track).
  bool get canTranslateSub {
    final id = _wantedSubId;
    if (id == null || id == 'no') return false;
    if (id.contains('/translated_')) return false; // already a translation
    return softSubs.any((s) => s.url == id) || File(id).existsSync();
  }

  /// Translate a subtitle to [targetIso] (ISO-639-1) and load the result as a
  /// new track. Uses the active external subtitle; if none is selected, falls
  /// back to the first source soft-sub (selecting it first). Best-effort; toasts
  /// progress + result, and never disturbs the original subtitle on failure.
  Future<void> translateCurrentSub(String targetIso) async {
    final id = _wantedSubId;
    String content;
    try {
      if (id != null && File(id).existsSync()) {
        content = await File(id).readAsString();
      } else {
        // The active soft-sub, else the first available one.
        Subtitle? target;
        for (final s in softSubs) {
          if (s.url == id) {
            target = s;
            break;
          }
        }
        target ??= softSubs.isNotEmpty ? softSubs.first : null;
        if (target == null) {
          _toast('No external subtitle to translate');
          return;
        }
        if (target.url != id) await setSoftSub(target); // select it first
        final resp = await _dio.get<String>(
          target.url,
          options: Options(
            responseType: ResponseType.plain,
            // Windows: same Cloudflare cookie rule as above (plan item R1).
            headers: desktopStreamHeaders(target.url, state.active?.headers),
            validateStatus: (_) => true,
          ),
        );
        content = resp.data ?? '';
      }
    } catch (_) {
      _toast('Couldn\'t load the subtitle');
      return;
    }
    if (content.trim().isEmpty) {
      _toast('Subtitle is empty');
      return;
    }
    _toast('Translating subtitles…');
    try {
      var lastPct = -1;
      final srt = await SubtitleTranslateService.instance.translate(
        content,
        targetIso,
        onProgress: (p) {
          final pct = (p * 100).round();
          if (pct != lastPct) {
            lastPct = pct;
            _toast('Translating subtitles… $pct%');
          }
        },
      );
      // Write to a real file and load by path: mpv reports a uri sub's id AS its
      // path, so `_wantedSubId` matches it and the sub-preference watcher won't
      // stomp it back to the original (a data: sub's id never matched). File subs
      // also render more reliably on Android than in-memory data.
      final dir = await getTemporaryDirectory();
      final out = File(
        '${dir.path}/translated_${targetIso}_${state.currentIndex}.srt',
      );
      await out.writeAsString(srt, flush: true);
      await player.setSubtitleTrack(
        SubtitleTrack.uri(out.path, title: 'Translated', language: targetIso),
      );
      _wantedSubId = out.path;
      _subApplied = true;
      _toast('Subtitles translated');
    } catch (_) {
      _toast('Couldn\'t translate subtitles');
    }
  }

  bool _subApplied = false; // remembered-subtitle restored for this episode
  bool _autoSubDlTried =
      false; // keyless auto-download fired at most once/episode
  String? _wantedSubId; // id/url of the subtitle we intend to keep selected
  bool _subReadyReapplied =
      false; // re-asserted the sub pref once at STATE_READY
  bool _autoTranslateTried = false; // auto-translate fired at most once/episode
  int _lastSubDriftCheckMs = 0; // throttle for the position-poll drift check

  /// Re-arm the subtitle preference when mpv drifted off the wanted sub.
  /// The tracks stream is the fast path; the position poll below is the net
  /// for drifts that arrive with no tracks event (HLS blip mid-episode).
  void _reapplyIfDrifted() {
    if (_manualSubtitleSelection || _wantedSubId == null || isClosed) return;
    if (player.state.track.subtitle.id != _wantedSubId) {
      _subApplied = false;
      _tryApplySubPref();
    }
  }

  /// If auto-translate is on and a target language is set, translate the current
  /// subtitle to it once per episode — unless the source already has a sub in
  /// that language (then the normal preference picks it, no translation needed).
  void _maybeAutoTranslate() {
    if (_autoTranslateTried) return;
    final prefs = sl<PlaybackPrefs>();
    if (!prefs.autoTranslateSubtitles) return;
    final target = prefs.translateSubtitleTo;
    if (target.isEmpty) return;
    if (softSubs.isEmpty && !canTranslateSub) return;
    // Skip when the source already offers the target language.
    final targetLang = languageByPref(target);
    if (targetLang != null) {
      for (final s in softSubs) {
        if (matchesSourceLang(s.lang, targetLang) ||
            matchesSourceLang(s.label ?? '', targetLang)) {
          return;
        }
      }
    }
    _autoTranslateTried = true;
    unawaited(translateCurrentSub(target));
  }

  /// Restore the title's remembered subtitle once per episode. 'off' turns subs
  /// off; otherwise match a soft-sub or embedded track by language/label.
  /// Embedded tracks load after open, so this is retried from the tracks stream
  /// until a match is found (or there's nothing to restore).
  void _tryApplySubPref() {
    if (_manualSubtitleSelection || _subApplied) return;
    // The show's own pick beats the global preference. Falls back to global
    // when this show has no memory — global behaviour is unchanged there.
    final show = showUrl;
    final remembered = (show != null && show.isNotEmpty)
        ? sl<TitlePrefsStore>().subtitleChoice(sourceId, show)
        : null;
    final prefRaw = remembered ?? sl<PlaybackPrefs>().subtitlePreference;
    if (Platform.isWindows) {
      AppLogger.instance.log(
        '[subtitle] choose · preference="${prefRaw.isEmpty ? 'auto' : prefRaw}" '
        'saved=${softSubs.length} embedded=${mediaSubtitleTracks.length}',
      );
    }

    // 'off' → subtitles off on every video.
    if (prefRaw == 'off') {
      player.setSubtitleTrack(SubtitleTrack.no());
      _wantedSubId = 'no';
      _subApplied = true;
      return;
    }
    // '' (Auto) → don't force anything.
    if (prefRaw.isEmpty) {
      _wantedSubId = null;
      _subApplied = true;
      return;
    }
    // A language code → source subtitle first, then embedded, then download.
    final prefLang = languageByPref(prefRaw);
    if (prefLang == null) {
      _subApplied = true;
      return;
    }
    // A downloaded file's saved subtitle may carry no readable language (an
    // HLS rendition, or a language written in a non-Latin script). The
    // download already kept only tracks in the preferred language, so use it
    // rather than showing none.
    final soft =
        pickPreferredSub(softSubs, prefLang) ??
        (Platform.isWindows && _openedLocalFile
            ? softSubs.where((s) => s.lang == kUnlabelledSubtitle).firstOrNull
            : null);
    if (soft != null) {
      unawaited(
        _setRemoteSub(
          soft.url,
          title: soft.label ?? soft.lang,
          language: soft.lang,
        ),
      );
      _subApplied = true;
      return;
    }
    for (final t in mediaSubtitleTracks) {
      final tLang = t.language ?? '';
      final tTitle = t.title ?? '';
      if (matchesSourceLang(tLang, prefLang) ||
          matchesSourceLang(tTitle, prefLang)) {
        player.setSubtitleTrack(t);
        _wantedSubId = t.id;
        _subApplied = true;
        return;
      }
    }
    // No source/embedded match — embedded tracks may still be loading; leave
    // _subApplied false so the tracks-stream retry re-checks. Fire the keyless
    // auto-download at most once per episode.
    final titleForSub = showTitle ?? scrobbleTitle;
    if (!_autoSubDlTried &&
        sl<PlaybackPrefs>().autoDownloadSubtitles &&
        (imdbId?.isNotEmpty == true ||
            tmdbId != null ||
            (titleForSub?.isNotEmpty == true))) {
      _autoSubDlTried = true;
      _fetchAndApplySubtitle(prefLang, title: titleForSub);
    }
  }

  /// Re-run the global subtitle preference against the current video (used by
  /// the in-player / Settings picker so a change applies immediately).
  void reapplyPreferredSubtitle() {
    _subApplied = false;
    _autoSubDlTried = false;
    // Windows only: phone and TV keep the plain re-apply below.
    if (Platform.isWindows &&
        sl<PlaybackPrefs>().subtitlePreference.isEmpty) {
      // Auto after Off is an actual transition: release the explicit "no"
      // track and restore the source default rather than leaving subs muted.
      if (softSubs.isNotEmpty) {
        final sourceDefault = softSubs.firstWhere(
          (sub) => sub.isDefault,
          orElse: () => softSubs.first,
        );
        unawaited(
          _setRemoteSub(
            sourceDefault.url,
            title: sourceDefault.label ?? sourceDefault.lang,
            language: sourceDefault.lang,
          ),
        );
      } else {
        player.setSubtitleTrack(SubtitleTrack.auto());
      }
    }
    _tryApplySubPref();
  }

  /// Keyless auto-download fallback. Calls [SubtitleDownloadService.find] with
  /// the title's imdb/tmdb id (or show title for id-less content) and the
  /// user's preferred language. On success, loads the first result directly
  /// from its remote URL via [SubtitleTrack.uri] — no temp-file step needed.
  /// Fully fire-and-forget: any error is silently swallowed so playback is
  /// never disrupted.
  void _fetchAndApplySubtitle(Language lang, {String? title}) {
    final epNum = currentEpisode.number?.toInt();
    // Capture gen so stale completions after an episode change are discarded.
    final capturedGen = _gen;
    unawaited(
      Future(() async {
        try {
          final subs = await SubtitleDownloadService().find(
            imdbId: imdbId,
            tmdbId: tmdbId,
            isTv: tmdbIsTv,
            // Use the episode's own season when it is known (downloaded
            // episodes carry it); otherwise assume season 1, which is right for
            // single-season shows. A mismatch just yields no result and never
            // a wrong-episode subtitle.
            season: tmdbIsTv
                ? (Platform.isWindows ? (currentEpisode.season ?? 1) : 1)
                : null,
            episode: tmdbIsTv ? epNum : null,
            title: title,
            iso2: lang.iso2,
            iso1: lang.iso1,
          );
          // Discard if the user moved to a different episode or a track was
          // already matched by the time the response arrived.
          if (capturedGen != _gen || _subApplied || subs.isEmpty) return;
          await _setRemoteSub(
            subs.first.url,
            title: lang.name,
            language: lang.iso2,
          );
          _subApplied = true;
        } catch (_) {
          // Silently ignored — playback continues without subtitles.
        }
      }),
    );
  }

  // Online subtitle search/download is wired in the player UI via
  // SubtitleSearchService (OpenSubtitles); results apply through
  // setSubtitleFromFile. Full subtitle styling + delay/sync are handled above.

  /// The message for a sweep that ended with nothing playable.
  ///
  /// [settled] is what to say when every source genuinely answered. When some
  /// of them did NOT — timed out, cooling off, waiting on a Cloudflare check —
  /// that verdict isn't ours to give: the episode may well be there on a
  /// source we never really asked. So say what happened instead, on the second
  /// line the error view already renders under the headline.
  static String _sweepError(String settled, List<SweepOutcome> outcomes) {
    final why = sweepFailureDetail(outcomes);
    if (why == null) return settled;
    return "Couldn't check every source\n$why";
  }

  /// A selected source is intentionally the only one checked. Tell the viewer
  /// whether it missed or could not be checked, and how to request a sweep.
  static String _selectedSourceError(
    String sourceName,
    String settled,
    List<SweepOutcome> outcomes,
  ) {
    final why = sweepFailureDetail(outcomes);
    return [
      if (why == null) settled else "Couldn't resolve from $sourceName\n$why",
      'Choose Auto Resolve to check other sources.',
    ].join('\n');
  }

  /// Resolves sources for [index] and starts the best one.
  /// [fromRoom] bypasses the viewer lock so the room can move viewers to the
  /// host's episode; all other callers leave it false so viewer taps stay blocked.
  ///
  /// [resetSourceCooldowns] is true for episode taps / Retry (try every source
  /// again). Auto next-episode leaves it false so a source that just timed out
  /// is not paid for again mid-binge.
  Future<void> openEpisode(
    int index, {
    bool fromRoom = false,
    bool resetSourceCooldowns = true,
    VideoSource? sourceOverride,
  }) async {
    if (_isRoomViewer && !fromRoom) return;
    _simklOpening = true;
    _simklPlayback?.stop();
    _simklPlayback = null;
    final gen = ++_gen;
    // A newer open supersedes any progressive Play still listening: drop its
    // late events at the source (the episode guard below is the backstop).
    await _cancelProgressive();
    await _persist(flush: true);
    // Only drop the pending resume when actually switching episodes — a
    // same-episode re-open (recovery/failover) must keep targeting it.
    if (index != state.currentIndex) _pendingResume = Duration.zero;
    _tried.clear();
    _stopDesktopLatePoll(); // Windows R5: the old open's poll ends here
    _freshLinksTried = false; // Windows R3: one fresh-links try per episode / cut
    _sourceHops = 0;
    _triedLocalFallback = false;
    _recovering = false;
    _skips = const []; // clear previous episode's skip markers
    _skipsForIndex = -1; // refetched when the new duration arrives
    _autoSkipped.clear(); // new episode → its OP/ED may auto-skip again
    _prefetchedNextForIndex = -1; // re-arm next-episode prefetch for the new ep
    _subApplied = false; // restore the remembered subtitle for the new episode
    _manualSubtitleSelection = false;
    _autoSubDlTried = false; // re-arm keyless auto-download for the new episode
    _wantedSubId = null; // clear the intended-sub tracking for the new episode
    _localSubCache.clear(); // drop the previous episode's downloaded soft-subs
    _subReadyReapplied = false; // re-arm the STATE_READY sub re-assert
    _autoTranslateTried = false; // re-arm auto-translate for the new episode
    _audioApplied = false; // restore the remembered audio track too
    emit(
      state.copyWith(
        currentIndex: index,
        error: () => null,
        loadingSources: true,
        sources: const [],
        active: () => null,
      ),
    );
    if (resetSourceCooldowns &&
        sl.isRegistered<PlaybackResolver>() &&
        (showUrl != null && ZmodeIds.isZ(showUrl!))) {
      sl<PlaybackResolver>().invalidateWinner(_episodeUrl(currentEpisode));
    }
    try {
      if (sourceOverride != null) {
        if (gen != _gen || isClosed) return;
        initialSource = null;
        await _openResolved([sourceOverride], gen);
        return;
      }
      final epUrl = _episodeUrl(currentEpisode);
      final downloaded = await _resolveDownloadedSources?.call(epUrl);
      if (gen != _gen || isClosed) return;
      final hasLocalSource = downloaded != null && downloaded.isNotEmpty;
      final useProgressive = shouldUseProgressivePlayback(
        progressiveAvailable: _useProgressive(epUrl),
        hasLocalSource: hasLocalSource,
      );
      if (hasLocalSource) {
        await _openResolved(downloaded, gen);
        // Windows: a downloaded episode without subtitles fetches them from
        // the source it came from while it plays (when online).
        if (Platform.isWindows) unawaited(_backfillLocalSubtitles(gen));
      } else if (localOnly) {
        emit(
          state.copyWith(
            loadingSources: false,
            error: () => 'No playable sources for this episode.',
          ),
        );
      } else if (useProgressive) {
        await _openProgressive(epUrl, gen);
      } else {
        final resolved = await _resolveNoted(epUrl);
        if (gen != _gen) return; // superseded by a newer open
        await _openResolved(resolved, gen);
      }
    } on NoSourceMatch catch (e) {
      // No BuildContext down here to call context.l10n — this mirrors
      // AppLocalizationsEn.noSourceHasThisYet verbatim.
      if (gen != _gen) return;
      emit(
        state.copyWith(
          loadingSources: false,
          error: () => e.selectedSourceName == null
              ? _sweepError('No source has this yet', e.outcomes)
              : _selectedSourceError(
                  e.selectedSourceName!,
                  // Windows: a source whose extension hit a "Stub!" (an
                  // Android class the Windows engine lacks) says so instead
                  // of blaming the title (plan item B2). Phone: unchanged.
                  DesktopExtensionUnsupported.deadEndText(
                    e.selectedSourceName!,
                    '${e.selectedSourceName} did not match this title.',
                  ),
                  e.outcomes,
                ),
        ),
      );
    } on EpisodeNotAvailable catch (e) {
      // Auto Resolve swept every installed source and none could serve this
      // episode. Worth saying which of the two it was: nothing has the show at
      // all, or something has it but not this episode — those send the viewer
      // somewhere different.
      if (gen != _gen) return;
      emit(
        state.copyWith(
          loadingSources: false,
          error: () => e.selectedSourceName == null
              ? _sweepError(
                  e.hadTitleMatch
                      ? "Episode ${e.episode} isn't available on any source yet"
                      : 'No source has this yet',
                  e.outcomes,
                )
              : _selectedSourceError(
                  e.selectedSourceName!,
                  e.hadTitleMatch
                      ? "Episode ${e.episode} isn't available from "
                            '${e.selectedSourceName}.'
                      // Windows: "uses an Android feature" wording for a
                      // source that hit a "Stub!" (plan item B2).
                      : DesktopExtensionUnsupported.deadEndText(
                          e.selectedSourceName!,
                          '${e.selectedSourceName} did not match this title.',
                        ),
                  e.outcomes,
                ),
        ),
      );
    } on EpisodeNotOnSource catch (e) {
      // The show matched fine — this one episode just isn't on that source.
      // Its own toString() carries the canonical (a raw storage key), so
      // build the message by hand instead of interpolating $e.
      if (gen != _gen) return;
      emit(
        state.copyWith(
          loadingSources: false,
          error: () => "Episode ${e.episode} isn't on this source yet",
        ),
      );
    } catch (e) {
      if (gen != _gen) return;
      emit(
        state.copyWith(
          loadingSources: false,
          error: () => 'Could not load sources: $e',
        ),
      );
    }
  }

  /// Progressive Play applies to metadata (`zm://`) episodes with a resolver
  /// behind them. Anything else (single-source sessions, tests without DI)
  /// keeps the one-shot [_resolveNoted] path exactly as before —
  /// [PlaybackResolver.resolveProgressive] only answers metadata urls.
  bool _useProgressive(String epUrl) =>
      sl.isRegistered<PlaybackResolver>() && ZmodeIds.isZ(epUrl);

  /// Drops the progressive subscription, if any. Late sweep events have no
  /// listener afterwards, so nothing can merge into a departed episode. (The
  /// sweep itself still ends via [PlaybackResolver.abortSweeps] from the
  /// player screen's dispose; unsubscribing is what disconnects THIS cubit.)
  Future<void> _cancelProgressive() async {
    final it = _progressive;
    _progressive = null;
    if (it != null) await it.cancel();
  }

  /// Z-mode Play that paints the first hit instead of awaiting the sweep.
  ///
  /// The FIRST event opens playback through [_openResolved], exactly as the
  /// one-shot resolve does; later events merge into the Sources sheet via
  /// [mergeArrivedStreams] without touching the playing stream. The
  /// pre-existing poll path still runs after open, untouched.
  Future<void> _openProgressive(String epUrl, int gen) async {
    await _cancelProgressive();
    final it = StreamIterator(
      sl<PlaybackResolver>().resolveProgressive(
        epUrl,
        category: _activeCategory,
      ),
    );
    _progressive = it;
    try {
      var first = true;
      while (await it.moveNext()) {
        if (gen != _gen || isClosed) return;
        final event = it.current;
        if (episodes.isEmpty ||
            state.currentIndex >= episodes.length ||
            _episodeUrl(currentEpisode) != epUrl) {
          return;
        }
        if (first) {
          first = false;
          if (!await _openResolved(
            event.streams,
            gen,
            waitForQualityPreference: true,
          )) {
            return;
          }
          if (gen != _gen || isClosed) return;
        } else {
          mergeArrivedStreams(epUrl, event.streams);
        }
        if (event.done) return;
      }
    } finally {
      if (identical(_progressive, it)) _progressive = null;
      await it.cancel();
    }
  }

  /// Opens playback on an already-resolved list — the tail of [openEpisode]
  /// shared by the one-shot resolve and the progressive first event, so both
  /// open identically. Returns false when nothing was pickable (error shown).
  Future<bool> _openResolved(
    List<VideoSource> resolved,
    int gen, {
    bool waitForQualityPreference = false,
  }) async {
    final poll = _pollSources;
    if (waitForQualityPreference && poll != null) {
      final preferredKind = availableCategories.length > 1
          ? (_activeCategory == 'dub' ? AudioKind.dub : AudioKind.sub)
          : AudioKind.unknown;
      resolved = await waitForPreferredQuality(
        initial: resolved,
        preferredQuality: _preferredQuality(),
        preferredKind: preferredKind,
        poll: () => poll(_episodeUrl(currentEpisode)),
        isStillCurrent: () => gen == _gen && !isClosed,
      );
      if (gen != _gen || isClosed) return false;
    }
    final blocked = engineFallback?.blockedUrls(
      currentEpisode.url,
      _activeCategory,
    );
    if (blocked != null && blocked.isNotEmpty) {
      resolved = resolved
          .where((source) => !blocked.contains(source.url))
          .toList();
    }
    emit(state.copyWith(sources: resolved, loadingSources: false));
    _buildQualityMenu(
      gen,
    ); // populate Auto/1080p/720p from the HLS master, if any
    // A mirror picked on the episode list wins outright, and is consumed
    // here so it only applies to the episode it was chosen for. Matched by
    // url against this resolve, falling back to the picked source itself
    // when the re-resolve hasn't produced it yet — the whole point is that
    // the two lists don't always agree.
    final chosen = initialSource;
    initialSource = null;
    final fromPick = chosen == null
        ? null
        : sourceId == stremioSourceId
        ? chosen
        : resolved.firstWhere((s) => s.url == chosen.url, orElse: () => chosen);
    // Windows: a torrent picked on the episode list is a hand pick, so it
    // says why the torrent engine could not stream it (see [_resolveTorrent]).
    if (fromPick != null && isDesktopEngineTorrent(fromPick)) {
      _desktopHandPickedTorrent = fromPick.url;
    }
    // Otherwise the source remembered for this title (e.g. Hindi), else the
    // adaptive default.
    // Let the audio cut narrow the default ONLY when the title actually
    // offers a choice between cuts. Aniyomi labels each video's cut but
    // exposes no toggle — the counts that drive it are CloudStream-only — so
    // narrowing to "sub" here quietly hid every dub server behind a switch
    // that does not exist. AudioKind.unknown matches nothing in a labelled
    // list, so pickDefault falls through to the whole pool: the best stream
    // of every server, which is what a source with no cut choice always did.
    final narrowTo = availableCategories.length > 1
        ? (_activeCategory == 'dub' ? AudioKind.dub : AudioKind.sub)
        : AudioKind.unknown;
    final pick =
        fromPick ??
        _preferredSource(resolved) ??
        pickDefault(
          resolved,
          prefer: narrowTo,
          preferQuality: _preferredQuality(),
        );
    if (pick == null) {
      emit(
        state.copyWith(error: () => 'No playable sources for this episode.'),
      );
      return false;
    }
    await _open(pick, gen: gen);
    _applyDefaultQuality();
    // Playback is running — collect the mirrors that resolved after the fast
    // return, so the Sources sheet ends up complete. Started here rather than
    // alongside the open above so it can't compete with the stream starting.
    if (!_openedLocalFile) {
      unawaited(_pollForMoreSources(_episodeUrl(currentEpisode)));
    }
    if (roomRole == RoomRole.host)
      onLocalPlayback?.call('episode', Duration.zero);
    return true;
  }

  /// Applies the user's [PlaybackPrefs.defaultQuality] over the adaptive default
  /// that [_open] just started. Defensive: a no-op when nothing matches (never
  /// throws), so 'auto' or an unavailable target keeps the current default.
  ///
  /// 'highest' selects the top HLS variant if any exist, else the top per-source
  /// quality. '1080p'/'720p'/'480p' select the matching HLS variant or source
  /// quality by label, falling back to the current default when absent.
  void _applyDefaultQuality() {
    // Per-title remembered quality wins over the global default.
    final pref = _preferredQuality();
    if (pref == 'auto') return;

    // HLS variants only. Those are renditions of the stream that's already
    // playing, so applying one keeps the same file, server and audio. A
    // provider that ships one stream per quality is handled where the source
    // is CHOSEN instead ([pickDefault]'s preferQuality) — swapping streams
    // mid-playback would land on a different file entirely.
    final variants = state.qualities; // already sorted high→low
    if (variants.isEmpty) return;

    if (pref == 'highest') {
      selectQuality(variants.first);
      return;
    }

    for (final v in variants) {
      if (v.quality == pref) {
        selectQuality(v);
        return;
      }
    }

    // The preferred resolution isn't offered → nearest available (e.g. 1080p
    // wanted but only 4K/720p → closest, higher on a tie).
    final wanted = resolutionPx(pref);
    if (wanted == null) return;
    final nearVar = _nearestByRes(variants, (v) => v.quality, wanted);
    if (nearVar != null) selectQuality(nearVar);
  }

  /// The resolution preference for the current title: its remembered pick if it
  /// has one, else the global default.
  String _preferredQuality() {
    final url = showUrl;
    return (url != null && url.isNotEmpty
            ? sl<TitlePrefsStore>().quality(sourceId, url)
            : null) ??
        sl<PlaybackPrefs>().defaultQuality;
  }

  /// The item whose label-resolution is closest to [wanted]. Inputs are sorted
  /// high→low, so a strict `<` keeps the HIGHER option on a tie.
  static T? _nearestByRes<T>(
    List<T> items,
    String? Function(T) labelOf,
    int wanted,
  ) {
    T? best;
    var bestDiff = 1 << 30;
    for (final it in items) {
      final px = resolutionPx(labelOf(it));
      if (px == null) continue;
      final d = (px - wanted).abs();
      if (d < bestDiff) {
        bestDiff = d;
        best = it;
      }
    }
    return best;
  }

  /// Switch to a specific source (sub/dub or quality change), preserving position.
  Future<void> switchSource(VideoSource s) => _open(s, seekTo: _lastPos);

  /// User explicitly picked a source from the Sources sheet — remember it for
  /// this title (by label) so the same one is preferred next time, then switch.
  Future<void> selectSource(VideoSource s) async {
    final url = showUrl;
    final label = s.label?.trim();
    // Windows: a torrent picked by hand says why the engine could not stream
    // it instead of moving on (see [_resolveTorrent]).
    if (isDesktopEngineTorrent(s)) _desktopHandPickedTorrent = s.url;
    if (url != null &&
        url.isNotEmpty &&
        label != null &&
        label.isNotEmpty) {
      await sl<TitlePrefsStore>().setSourceLabel(sourceId, url, label);
    }
    await switchSource(s);
  }

  /// Windows: the torrent link the viewer picked by hand, if any. Only that
  /// one shows why the desktop engine could not stream it; a torrent reached
  /// by the automatic pick or failover moves on to the next link instead.
  String? _desktopHandPickedTorrent;

  // Language tokens used to re-match a remembered source across re-resolves
  // (URLs/sizes change, but the language usually persists in the label).
  static const List<String> _langTokens = [
    'hindi',
    'english',
    'tamil',
    'telugu',
    'malayalam',
    'kannada',
    'bengali',
    'marathi',
    'punjabi',
    'japanese',
    'korean',
    'dual',
    'multi',
    'org',
  ];

  static String? _langOf(String label) {
    final l = label.toLowerCase();
    for (final t in _langTokens) {
      if (l.contains(t)) return t;
    }
    return null;
  }

  /// The resolved source matching the title's remembered pick: exact label
  /// first, else same language token. Null when nothing was remembered/matched.
  VideoSource? _preferredSource(List<VideoSource> sources) {
    final url = showUrl;
    if (url == null) return null;
    if (sourceId == stremioSourceId) {
      return sl<TitlePrefsStore>().preferredStremioLink(
        currentEpisode.url,
        sources,
        showUrl: url,
      );
    }
    final saved = sl<TitlePrefsStore>().sourceLabel(sourceId, url);
    if (saved == null) return null;
    for (final s in sources) {
      if ((s.label ?? '').trim() == saved) return s; // exact
    }
    final lang = _langOf(saved);
    if (lang != null) {
      for (final s in sources) {
        if (_langOf(s.label ?? '') == lang) return s; // same language
      }
    }
    return null;
  }

  /// Builds the quality menu from the first HLS master among `state.sources`
  /// (independent of which source plays by default). Fire-and-forget; the menu
  /// appears once the master is fetched + parsed. Resets prior quality state.
  void _buildQualityMenu(int gen) {
    emit(state.copyWith(qualities: const [], activeQuality: () => null));
    _hlsMaster = null;

    // `container` is only as good as the plugin that set it: MovieBox and
    // friends serve a real HLS master but never set the m3u8 flag, so trusting
    // the tag alone meant giving up before even looking and the Quality button
    // hid itself. CloudStream doesn't notice because ExoPlayer sniffs the
    // stream rather than reading the plugin's paperwork.
    //
    // So try three rungs, cheapest first, and stop at the first that yields a
    // ladder: the tag, then the url, then an actual look at the bytes.
    bool playable(VideoSource s) =>
        s.container != SourceContainer.torrent &&
        (s.drmKid == null || s.drmKid!.isEmpty);

    VideoSource? tagged;
    VideoSource? byUrl;
    for (final s in state.sources) {
      if (!playable(s)) continue;
      if (tagged == null && s.container == SourceContainer.hls) tagged = s;
      if (byUrl == null && looksLikeHlsUrl(s.url)) byUrl = s;
    }
    // Last resort: whatever is actually playing. Sniffed, so a non-playlist
    // costs one ranged request and is dropped.
    final active = state.active;
    final guess = (active != null && playable(active))
        ? active
        : state.sources.where(playable).firstOrNull;

    final candidate = tagged ?? byUrl ?? guess;
    if (candidate == null) return;
    _hlsMaster = candidate;
    // Only the last rung is a guess; the first two are known playlists and
    // keep issuing exactly the request they always did.
    final sniff = tagged == null && byUrl == null;
    // Once per episode open. Kept because this line (plus the status below)
    // is what identified a DASH stream being fed to an HLS-only parser —
    // reading the code twice had produced two wrong answers.
    debugPrint(
      '[quality] candidate=${candidate.label ?? candidate.url} '
      'container=${candidate.container.name} sniff=$sniff',
    );
    fetchHlsVariants(candidate.url, candidate.headers, _dio, sniff: sniff).then(
      (vs) {
        debugPrint(
          '[quality] variants=${vs.length} '
          '${vs.map((v) => v.quality).join(",")}',
        );
        if (gen == _gen && vs.length > 1) {
          emit(state.copyWith(qualities: vs));
          // Variants arrive async (after the initial open), so re-apply the
          // default-quality pref now that the HLS ladder is known.
          _applyDefaultQuality();
        } else if (vs.length <= 1) {
          // Not a ladder after all — don't leave a non-HLS source pinned as the
          // master, or selectQuality would reopen the wrong thing.
          if (gen == _gen && sniff) _hlsMaster = null;
        }
      },
    );
  }

  /// Switch the HLS resolution. [v] == null → Auto (highest); otherwise the
  /// chosen variant. Keeps the MASTER playlist open and pins the rung via mpv's
  /// `hls-bitrate` rather than opening the bare variant URL — some masters
  /// (e.g. AnimeSalt) carry audio in separate renditions, so a bare video
  /// variant would play silently. Resumes at the live position.
  Future<void> selectQuality(HlsVariant? v) async {
    final master = _hlsMaster;
    if (master == null) return;
    // Target the variant by bitrate; 'max' for Auto (or when BANDWIDTH is
    // missing, since we can't pin precisely without it).
    final target = (v == null || v.bandwidth <= 0) ? 'max' : '${v.bandwidth}';
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty('hls-bitrate', target);
      } catch (_) {}
    }
    await _open(
      VideoSource(
        url: master.url, // always the master — preserves the audio renditions
        quality: v?.quality ?? 'auto',
        container: SourceContainer.hls,
        headers: master.headers,
        kind: master.kind,
        audioLang: master.audioLang,
        subtitles: master.subtitles,
      ),
      seekTo: _lastPos,
    );
    emit(state.copyWith(activeQuality: () => v));
  }

  /// Persist a manual quality pick — per-title (this movie/series) AND globally
  /// (so new titles start at the same preference). Best-effort.
  void _rememberQuality(String label) {
    final url = showUrl;
    if (url != null && url.isNotEmpty) {
      sl<TitlePrefsStore>().setQuality(sourceId, url, label);
    }
    sl<PlaybackPrefs>().setDefaultQuality(label);
  }

  /// User explicitly chose an HLS variant in the Quality sheet (null = Auto):
  /// remember it, then apply. (Programmatic [selectQuality] does NOT persist, so
  /// applying a 'highest'/fallback pick can't overwrite the user's stored label.)
  Future<void> chooseQuality(HlsVariant? v) async {
    _rememberQuality(v?.quality ?? 'auto');
    await selectQuality(v);
  }

  // Quality means renditions of the stream that's playing — the HLS ladder
  // above, or the tracks mpv found inside it ([mediaVideoTracks]). It used to
  // ALSO list the distinct quality labels across every resolved source, but
  // those are separate files on separate servers: picking one swapped the
  // stream, its audio and its subtitles for whichever mirror happened to carry
  // that label. Choosing between mirrors is what the Sources sheet is for.

  // Active torrent stream (Phase 1: one at a time). Null for normal playback.
  String? _activeTorrentId;
  StreamSubscription<TorrentProgress>? _torrentSub;

  /// Streams a torrent [s] into a local http url, driving [PlayerState.torrentPhase]
  /// as a buffering overlay. Returns a playable local-url source, or null if it
  /// couldn't (a clean error is emitted, no throw). Stops any previous torrent.
  Future<VideoSource?> _resolveTorrent(VideoSource s, int g) async {
    // Windows always streams torrents through the desktop engine
    // ([DesktopTorrentService]), like Android's native one. A hand pick says
    // why it failed instead of moving on.
    final desktopByHand =
        Platform.isWindows && _desktopHandPickedTorrent == s.url;
    if (Platform.isWindows) _desktopHandPickedTorrent = null;
    await _stopTorrent();
    if (g != _gen || isClosed) return null;
    emit(
      state.copyWith(torrentPhase: () => 'Finding peers…', error: () => null),
    );
    final subscription = sl<TorrentService>().events().listen((p) {
      if (g != _gen) return;
      final txt = switch (p.state) {
        TorrentState.finding => 'Finding peers…',
        TorrentState.buffering =>
          'Buffering ${(p.bufferPct * 100).clamp(0, 100).toStringAsFixed(0)}%'
              '${p.peers > 0 ? ' · ${p.peers} peers' : ''}',
        TorrentState.ready => 'Starting…',
        TorrentState.error => 'Finding peers…',
      };
      emit(state.copyWith(torrentPhase: () => txt));
    });
    _torrentSub = subscription;
    try {
      // A local progressive stream — treated as a plain file (mp4 tuning, no
      // headers), keeping the original quality/label/subs.
      final t = await startTorrentPlayback(
        sl<TorrentService>(),
        s,
        allowMobileData: sl<TorrentPrefs>().allowMobileData,
      );
      await subscription.cancel();
      if (identical(_torrentSub, subscription)) _torrentSub = null;
      if (g != _gen || isClosed) return null;
      _activeTorrentId = t.id;
      _desktopTorrentByHand = desktopByHand;
      emit(state.copyWith(torrentPhase: () => null));
      return t.source;
    } catch (e) {
      await subscription.cancel();
      if (identical(_torrentSub, subscription)) _torrentSub = null;
      if (g != _gen || isClosed) return null;
      final msg = (e is PlatformException && e.code == 'wifi_only')
          ? 'Torrents are set to Wi-Fi only. Turn on mobile data for torrents '
                'in Settings › Torrents.'
          : "Couldn't stream this torrent — no peers or it timed out. "
                'Try another source.';
      // Windows engine: no metadata, no peers or a stall moves on to the next
      // server or source; the message shows only when nothing is left.
      if (Platform.isWindows) {
        // Picked by hand: say why, rather than playing another link.
        if (desktopTorrentFallback(byHand: desktopByHand) ==
            DesktopTorrentFallback.showMessage) {
          debugPrint('[player] hand-picked torrent failed on Windows ($e)');
          _showDesktopTorrentFailed(msg);
          return null;
        }
        debugPrint('[player] torrent failed on Windows ($e) — trying the next');
        emit(state.copyWith(torrentPhase: () => null));
        unawaited(
          _skipDesktopTorrent(
            s,
            g,
            onNothingLeft: () => _showDesktopTorrentFailed(msg),
          ),
        );
        return null;
      }
      emit(
        state.copyWith(
          torrentPhase: () => null,
          loadingSources: false,
          error: () => msg,
        ),
      );
      return null;
    }
  }

  /// Windows: the desktop engine could not stream [torrent], which the viewer
  /// did not pick by hand (automatic pick, failover). It is marked tried and
  /// the next untried link plays instead, else the next source; when neither
  /// is left, [onNothingLeft] says why (the engine's failure message). Runs
  /// after the open that reached the torrent has unwound, and stops if a
  /// newer open took over.
  Future<void> _skipDesktopTorrent(
    VideoSource torrent,
    int g, {
    required void Function() onNothingLeft,
  }) async {
    await Future<void>.delayed(Duration.zero);
    if (g != _gen || isClosed) return;
    _tried.add(torrent.url);
    debugPrint('[player] torrent link skipped on Windows — trying the next one');
    final untried = state.sources
        .where((s) => !_tried.contains(s.url))
        .toList();
    final next =
        pickPlaybackFallback(
          failed: torrent,
          sources: untried,
          triedUrls: _tried,
          preferredQuality: _preferredQuality(),
        ) ??
        pickDefault(
          untried,
          prefer: torrent.kind,
          preferQuality: _preferredQuality(),
        );
    if (next != null) {
      await _open(next, seekTo: _lastPos);
      _applyDefaultQuality();
      return;
    }
    if (await _tryNextSource()) return;
    if (g != _gen || isClosed) return;
    onNothingLeft();
  }

  /// Windows: says the torrent could not be streamed
  /// ([message]) once no other link or source is left to try.
  void _showDesktopTorrentFailed(String message) {
    emit(
      state.copyWith(
        torrentPhase: () => null,
        loadingSources: false,
        error: () => message,
      ),
    );
  }

  /// Windows: the torrent link whose local
  /// stream the open of generation [_desktopTorrentGen] plays, until it shows
  /// a first frame or is left. Null otherwise.
  VideoSource? _desktopTorrentSource;

  /// The generation [_desktopTorrentSource] was opened under.
  int _desktopTorrentGen = -1;

  /// When the player opened [_desktopTorrentSource]'s local stream.
  DateTime? _desktopTorrentOpenedAt;

  /// Whether the viewer picked the active torrent by hand.
  bool _desktopTorrentByHand = false;

  /// Gives a torrent [kDesktopTorrentStartWindow] to show a first frame.
  Timer? _desktopTorrentStartTimer;

  /// Windows: watches the torrent [torrent] (null for any other
  /// link, which only clears the watch) whose local stream the open of
  /// generation [g] plays. Without a first frame within
  /// [kDesktopTorrentStartWindow], the torrent is left (see
  /// [_leaveDesktopTorrent]). Phone and TV never arm it.
  void _armDesktopTorrentStartWatch(VideoSource? torrent, int g) {
    _desktopTorrentStartTimer?.cancel();
    _desktopTorrentStartTimer = null;
    _desktopTorrentSource = torrent;
    _desktopTorrentGen = g;
    _desktopTorrentOpenedAt = torrent == null ? null : DateTime.now();
    if (torrent == null) return;
    _desktopTorrentStartTimer = Timer(kDesktopTorrentStartWindow, () {
      if (isClosed || g != _gen) return;
      unawaited(_leaveDesktopTorrent('no first frame in time'));
    });
  }

  /// Windows: gives up the torrent being opened ([why] goes to the
  /// app log) when it still has not shown a first frame: stops the player and
  /// the torrent, then says why for a hand pick, else moves on to the next
  /// link or source ([_skipDesktopTorrent]). A torrent already playing is
  /// never left.
  Future<void> _leaveDesktopTorrent(String why) async {
    final torrent = _desktopTorrentSource;
    final g = _desktopTorrentGen;
    if (torrent == null ||
        isClosed ||
        g != _gen ||
        !shouldLeaveDesktopTorrent(
          engineOn: Platform.isWindows,
          watching: true,
          started: _startedThisSource,
        )) {
      return;
    }
    _desktopTorrentSource = null;
    _desktopTorrentOpenedAt = null;
    _desktopTorrentStartTimer?.cancel();
    _desktopTorrentStartTimer = null;
    final byHand = _desktopTorrentByHand;
    _desktopTorrentByHand = false;
    AppLogger.instance.log(
      '[player] torrent did not start on Windows ($why): leaving it',
      level: 'W',
    );
    // Held while leaving, so the errors mpv reports for the stopped local
    // stream do not start a second failover (the same flag the failover
    // paths hold while they open the next link).
    _recovering = true;
    try {
      await _stopQuietly();
      await _stopTorrent();
      if (isClosed || g != _gen) return;
      if (desktopTorrentFallback(byHand: byHand) ==
          DesktopTorrentFallback.showMessage) {
        _showDesktopTorrentFailed(kTorrentStreamFailedMessage);
        return;
      }
      emit(state.copyWith(torrentPhase: () => null));
      await _skipDesktopTorrent(
        torrent,
        g,
        onNothingLeft: () =>
            _showDesktopTorrentFailed(kTorrentStreamFailedMessage),
      );
    } finally {
      _recovering = false;
    }
  }

  /// Stops the active torrent (if any) and cleans up its listener.
  Future<void> _stopTorrent() async {
    final id = _activeTorrentId;
    final subscription = _torrentSub;
    _activeTorrentId = null;
    _torrentSub = null;
    final stopping = id != null || subscription != null
        ? sl<TorrentService>().stop(id ?? '')
        : Future<void>.value();
    try {
      await Future.wait<void>([
        stopping,
        if (subscription != null) subscription.cancel(),
      ]);
    } catch (_) {}
  }

  Future<void> _open(
    VideoSource s, {
    Duration? seekTo,
    int? gen,
    // When set, mpv plays this URL instead of [s.url] while [s] stays the active
    // source (so the picker highlight is unchanged). Used to transparently swap
    // a Cloudflare-blocked Aniyomi stream onto its hidden proxy fallback.
    String? playUrlOverride,
    bool softwareDecodeRetry = false,
    // Windows only (plan item R2): open with the "safe" profile, used by the
    // one safe second try: no audio-track trimming, plain demuxer options and
    // a 15 s start window. Always passed together with softwareDecodeRetry.
    bool desktopSafeProfile = false,
  }) async {
    final g = gen ?? ++_gen;
    // A new file starts its own timeline: never add a key press to a seek
    // target from the previous one.
    _pendingSeekTarget = null;
    // Windows: error lines from the previous link say nothing about this one.
    _desktopErrorLog.clear();
    _desktopSilentErrors.clear();
    if (!isTorrentUrl(s.url) &&
        (_activeTorrentId != null ||
            _torrentSub != null ||
            state.torrentPhase != null)) {
      emit(state.copyWith(torrentPhase: () => null));
      unawaited(_stopTorrent().catchError((_) {}));
    }
    if (sourceId == stremioSourceId) {
      _stremioSubtitleSource = s;
      if (!peek && !IncognitoMode.on && sl.isRegistered<TitlePrefsStore>()) {
        final store = sl<TitlePrefsStore>();
        final episodeUrl = currentEpisode.url;
        final show = showUrl;
        unawaited(store.rememberStremioLink(episodeUrl, s).catchError((_) {}));
        if (show != null && show.isNotEmpty) {
          unawaited(
            store
                .rememberStremioBingeGroup(show, s.bingeGroup)
                .catchError((_) {}),
          );
        }
      }
    }
    _simklPlayback?.update(
      positionMs: _lastPos.inMilliseconds,
      durationMs: _lastDur.inMilliseconds,
      playing: false,
    );
    _simklOpening = true;
    final invalidatesSoftwareRetry = shouldInvalidateSoftwareDecoderRetry(
      retryInProgress: _softwareDecodeRetryInProgress,
      openingRetry: softwareDecodeRetry,
    );
    final openToken = _lifecycle.beginOpen();
    if (openToken < 0) return;
    // DRM (clearkey CENC/DASH) can't play in mpv — hand off to the native
    // ExoPlayer player, which does clearkey natively. The handoff launches that
    // player + closes this screen; if no handoff is wired, fall through (it'll
    // just fail to start, exactly as before this feature).
    if (s.isDrm && onDrmSource != null) {
      onDrmSource!(s);
      return;
    }
    // Torrent sources stream through the native engine into a local http url,
    // which then opens exactly like any progressive file. This branch is the
    // ONLY torrent-specific code in the open path; direct urls skip it entirely.
    VideoSource? desktopTorrent;
    if (isTorrentUrl(s.url)) {
      final torrent = s;
      final resolved = await _resolveTorrent(s, g);
      if (g != _gen || resolved == null)
        return; // superseded or failed (error emitted)
      if (Platform.isWindows && isDesktopEngineTorrent(torrent)) {
        desktopTorrent = torrent;
      }
      s = resolved;
    }
    _startTimer?.cancel();
    _startedThisSource = false; // reset; set true once this source plays
    _armDesktopTorrentStartWatch(desktopTorrent, g);
    // Every (re)open is a new file to mpv, which forgets the subtitle
    // selection. Re-arm the preference + the STATE_READY re-assert so a
    // same-episode reopen (failover, quality switch, retry) re-applies the
    // wanted sub instead of playing on muted. ponytail: two flags, no logic.
    _subApplied = false;
    _subReadyReapplied = false;
    // Remember local-file playback for [_tryNextSource]: only plain paths and
    // file/content URIs count — http(s), including torrent-resolved local
    // servers, keeps today's failover behaviour.
    final scheme = Uri.tryParse(s.url)?.scheme.toLowerCase() ?? '';
    _openedLocalFile =
        scheme.isEmpty || scheme == 'file' || scheme == 'content';
    // A source that never produces a frame and emits no error (a 403 HLS
    // playlist mpv retries forever) used to spin forever: the error listener
    // needs an error event, so it never fires. Arm the failover for the
    // never-started case — a first frame within the window cancels it.
    // Torrents excluded (pieces take a while).
    _neverStartedTimer?.cancel();
    final openGen = g;
    // The normal window is 30 s, the same as the phone's start timeout. The
    // Windows safe second try (R2) gets only 15 s: that link already failed
    // once, so it does not get the full wait again.
    final startWindow = desktopSafeProfile
        ? kDesktopSafeRetryWatchdog
        : const Duration(seconds: 30);
    _neverStartedTimer = Timer(startWindow, () async {
      if (openGen != _gen ||
          _startedThisSource ||
          _recovering ||
          _activeTorrentId != null) {
        return;
      }
      // Windows: say in the app log why the link was left. Awaited so the
      // line carries this dead link's decoder, tracks and mpv errors, not
      // the next link's (failover stops the player and _open clears the
      // error lists). The checks are repeated because the link may have
      // started, been replaced or the player closed during the mpv reads.
      if (Platform.isWindows) {
        await _logDesktopSilentLink(s, 'no first frame in time', false);
        if (isClosed ||
            openGen != _gen ||
            _startedThisSource ||
            _recovering ||
            _activeTorrentId != null) {
          return;
        }
      }
      _failoverToNext();
    });
    _armDesktopSilentWatch(s, openGen);
    emit(
      state.copyWith(
        active: () => s,
        error: () => null,
        loadingAddonSubtitles: false,
        addonSubtitlesChecked: false,
      ),
    );
    // When auto-resume is off, ignore the saved resume mark and start from the
    // explicit seek (a mid-session source/quality switch) or the very start.
    // In a Watch Together room the room position is authoritative, not the
    // user's personal mark.
    final autoResume =
        sl<PlaybackPrefs>().autoResume && roomRole == RoomRole.none;
    final mark = autoResume
        ? resume.get(sourceId, _showKey, currentEpisode.id)
        : null;
    var resumeAt = (mark != null && !mark.finished)
        ? mark.position
        : Duration.zero;
    // Fallback when the per-episode ResumeStore key didn't match (the provider
    // regenerated the episode's opaque data id between sessions): resume from
    // the position the Continue Watching entry itself recorded. First open only
    // — consume it so a later source/quality switch keeps the live position.
    if (autoResume &&
        resumeAt <= Duration.zero &&
        initialResume > Duration.zero) {
      resumeAt = initialResume;
    }
    if (forceInitialResume && initialResume > Duration.zero) {
      resumeAt = initialResume;
    }
    forceInitialResume = false;
    initialResume = Duration.zero;
    // A fresh resume-open (no explicit seekTo) arms the pending-resume target so
    // a re-open that fires before we've reached it can't pull us back.
    if ((seekTo == null || seekTo <= Duration.zero) &&
        resumeAt > Duration.zero) {
      _pendingResume = resumeAt;
    }
    // Windows (plan item P5): remember which start is a saved mark. A reopen
    // at the live position (switch / quality) is not one, unless the player
    // is still aiming for the earlier saved mark (kept by the check below).
    if ((seekTo == null || seekTo <= Duration.zero) &&
        resumeAt > Duration.zero) {
      _desktopSavedMark = resumeAt;
    } else if (_pendingResume != _desktopSavedMark) {
      _desktopSavedMark = Duration.zero;
    }
    // A source/quality switch passes seekTo: _lastPos to keep the position. But
    // right after a resume-open _lastPos is still ~0, so an early default-quality
    // switch would re-open near 0 and wipe the resume. Keep targeting the pending
    // resume until we've actually reached it; otherwise honor seekTo / the mark.
    final base = (seekTo != null && seekTo > Duration.zero) ? seekTo : resumeAt;
    final start = _pendingResume > base ? _pendingResume : base;
    // Ensure mpv tuning (incl. the HLS fake-extension relaxation) is applied
    // before opening — otherwise the first file opens without it (black screen
    // on AnimeSalt/AnimixStream-style streams).
    await _mpvConfigured;
    if (g != _gen || isClosed || !_lifecycle.canContinue(openToken)) return;
    // HLS needs the fake-extension relaxation + per-segment reconnect
    // (http_persistent=0) for anti-leech CDNs. But forcing http_persistent=0 on
    // a progressive MP4 makes file-hosts throttle/drop it mid-stream (a fresh
    // TCP per read) — the "movie freezes in the middle" report. So apply that
    // string only to HLS; let MP4 use persistent connections (mpv's default).
    var playUrl = playUrlOverride ?? s.url;
    // Netflix-style masters name ~18 alternate audio tracks. FFmpeg opens all
    // of them and pulls segments from each before it will show a frame (~31s
    // measured on CNC). Hand mpv one audio track and attach the rest on demand,
    // which is what ExoPlayer does natively. Any failure keeps the original url.
    _audioRenditions = const [];
    _keptAudioUri = null;
    var trimmedLocal = false;
    // The Windows safe second try (R2) skips the trim: a rewritten local
    // master is one more thing that can break a link that already failed.
    if (playUrlOverride == null &&
        !desktopSafeProfile &&
        s.container == SourceContainer.hls) {
      final trimmed = await _trimMasterAudio(s);
      if (g != _gen || isClosed || !_lifecycle.canContinue(openToken)) return;
      if (trimmed != null) {
        playUrl = trimmed;
        trimmedLocal = true;
      }
    }
    final plat = player.platform;
    final setupSteps = <Future<void> Function()>[];
    if (plat is NativePlayer) {
      final hwdecOverride = softwareDecoderOverride(
        retryWithSoftware: softwareDecodeRetry,
        fallbackActive: _softwareDecoderFallbackActive,
        preferredHwdec: sl<PlaybackPrefs>().hwdecValue,
      );
      if (hwdecOverride != null) {
        setupSteps.add(() async {
          await plat.setProperty('hwdec', hwdecOverride);
          _softwareDecoderFallbackActive = softwareDecodeRetry;
        });
      }
      final isHls = s.container == SourceContainer.hls;
      // Opening a LOCAL playlist makes FFmpeg clamp nested protocols to
      // 'file,crypto,data', so the https renditions inside it are refused
      // ("Protocol 'https' not on whitelist"). Re-allow them for that case only.
      // mpv splits this option on commas, so a value that CONTAINS commas has
      // to use its %n% length escape or the whole string is rejected (-4).
      const protos = 'file,crypto,data,http,https,tcp,tls';
      final whitelist = ',protocol_whitelist=%${protos.length}%$protos';
      setupSteps.add(
        () => plat.setProperty(
          'demuxer-lavf-o',
          // Windows safe second try (R2): no http_persistent=0 and no
          // analyzeduration cap, only the extension relaxation. The property
          // is sticky, so the next normal open writes its own value again.
          // (The safe try never trims, so it never needs the whitelist.)
          desktopSafeProfile
              ? kDesktopSafeRetryDemuxerOptions
              : ((isHls
                        ? 'extension_picky=0,allowed_extensions=ALL,'
                              'http_persistent=0,analyzeduration=2000000'
                        : 'extension_picky=0,allowed_extensions=ALL,'
                              'analyzeduration=2000000') +
                    (trimmedLocal ? whitelist : '')),
        ),
      );
      // Progressive MP4 file hosts often drop the connection right after a
      // range-request seek (resume / scrub), which stalls playback at the seek
      // point. Let libavformat reconnect and continue — what ExoPlayer (and so
      // CloudStream) does natively. HLS reconnects per-segment already.
      if (!isHls) {
        setupSteps.add(
          () => plat.setProperty(
            'stream-lavf-o',
            'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,'
                'reconnect_delay_max=30',
          ),
        );
      }
      // Set mpv's `start` BEFORE loadfile so it opens AT the resume position (a
      // range request to that offset), the way CloudStream sets the start
      // position at prepare time. media_kit's own Media.start is applied late —
      // in its playlist-pos callback, AFTER the file already began decoding at
      // 0 — so slow remote MP4s (file hosts) ignore it and land back at 0. We
      // set it ourselves before open, and to '0' otherwise (the property is
      // sticky across files, so it must be reset every open).
      setupSteps.add(
        () => plat.setProperty(
          'start',
          start > Duration.zero
              ? (start.inMilliseconds / 1000).toStringAsFixed(3)
              : '0',
        ),
      );
    }
    _isProxiedStream = playUrl.startsWith('http://127.0.0.1');
    // A direct Aniyomi stream can hang on Cloudflare without a clean mpv error —
    // arm a start watchdog to swap to its hidden proxy fallback if it never
    // starts. Aniyomi-only + direct-only, so other sources are untouched.
    _startTimer?.cancel();
    if (playUrlOverride == null &&
        sourceId.startsWith('ani:') &&
        !_isProxiedStream &&
        s.proxyUrl != null) {
      _startTimer = Timer(const Duration(seconds: 10), () {
        if (g == _gen &&
            !isClosed &&
            _lifecycle.canContinue(openToken) &&
            !_startedThisSource) {
          _open(s, seekTo: _lastPos, gen: g, playUrlOverride: s.proxyUrl);
        }
      });
    }
    setupSteps.add(() async {
      if (!softwareDecodeRetry) {
        _softwareDecodeRetried = false;
        _softwareDecodeRetryInProgress = false;
        _softwareDecodeRetryGeneration = null;
        _softwareDecodeRetryError = null;
        if (invalidatesSoftwareRetry) _recovering = false;
      }
      // Windows (plan item R1): add the saved Cloudflare cookie, its
      // User-Agent and an Origin for a host that was verified, never
      // replacing a header the source set. Matched against the real link
      // (s.url) when mpv opens a trimmed local copy of its playlist; a local
      // proxy URL matches no stored host and is left alone. Other platforms
      // get s.headers unchanged.
      final headers = Platform.isWindows
          ? desktopStreamHeaders(trimmedLocal ? s.url : playUrl, s.headers)
          : s.headers;
      DesktopHangWatch.step('player open');
      await player.open(Media(playUrl, httpHeaders: headers));
      if (g == _gen && !isClosed) {
        _simklOpening = false;
        _syncSimkl();
      }
    });
    if (g != _gen || isClosed || !_lifecycle.canContinue(openToken)) return;
    final didOpen = await _lifecycle.runPlayerOpenSteps(openToken, setupSteps);
    if (!didOpen || g != _gen || isClosed) return;
    // Discord Rich Presence: announce the episode now playing.
    _pushDiscordWatching();
    // Some streams ignore Media.start (the seek-on-open doesn't take), so the
    // user lands back at 0. Verify a moment later and re-seek if needed.
    if (start > Duration.zero) {
      _verifyResume(start, g);
      _resumeWatchdog(g);
    }
    // Styled subtitles (libass) can silently fail to render on some sources (a
    // missing font glyph, an unfetchable sub) — tell the user how to recover,
    // once per player session, only when the mode is actually on.
    if (!_libassNoticeShown && sl<PlaybackPrefs>().styledSubtitles) {
      _libassNoticeShown = true;
      _toast(
        "If subtitles don't show, turn off Styled subtitles (libass) in "
        'Settings and reopen.',
        duration: const Duration(seconds: 4),
      );
    }
    // Apply the preferred speed ONCE, now that a media is actually loaded
    // (setting it before any open doesn't stick). Mid-session overlay changes
    // are never clobbered afterwards.
    if (!_defaultRateApplied) {
      _defaultRateApplied = true;
      final url = showUrl;
      final perTitle = (url != null && url.isNotEmpty)
          ? sl<TitlePrefsStore>().speed(sourceId, url)
          : null;
      player.setRate(perTitle ?? sl<PlaybackPrefs>().defaultSpeed);
    }
    // Seed the source's default subtitle ONLY in Auto mode. With a specific
    // language / Off preference, _tryApplySubPref is the sole authority —
    // seeding a default here would race and CLOBBER the preferred pick (proven:
    // the seed's setSubtitleTrack lands after the preferred one and mpv shows
    // the seed). For Auto, the seed gives the user the source's default sub.
    if (s.subtitles.isNotEmpty &&
        sl<PlaybackPrefs>().subtitlePreference.isEmpty) {
      final sub = s.subtitles.firstWhere(
        (x) => x.isDefault,
        orElse: () => s.subtitles.first,
      );
      await _setRemoteSub(
        sub.url,
        title: sub.label ?? sub.lang,
        language: sub.lang,
      );
    }
    _reapplySync(); // restore sub/audio delay (mpv clears it on a new file)
    applySubtitleStyle(); // restore subtitle size/colour/background
    _tryApplySubPref(); // apply the global subtitle preference (off / lang / auto)
  }

  /// Stop playback, swallowing anything the platform throws.
  ///
  /// Only called on the paths that have already given up, where a failure to
  /// stop must not replace the error the user is about to read.
  Future<void> _stopQuietly() async {
    try {
      await player.stop();
    } catch (_) {
      /* already gone */
    }
  }

  /// Errors about the things AROUND the video rather than the video itself:
  /// a missing output device, a failed subtitle track, a filter this mpv
  /// build wasn't compiled with (dynaudnorm on some Android builds — mpv
  /// plays on fine without it). None mean the stream is unplayable, and
  /// cycling sources would not fix any of them.
  static bool isHarmlessPlaybackError(String message) {
    const harmless = [
      'audio device',
      'audio output',
      'subtitle',
      'sub file',
      'fontconfig',
      'libass',
      'ffmpeg-fallback',
      'dynaudnorm',
    ];
    return harmless.any(message.toLowerCase().contains);
  }

  /// Try the next source after the current one fails (dead/DRM/unsupported),
  /// preserving the live position and the audio kind.
  Future<void> _onPlaybackError(String e) async {
    debugPrint('[player] error: $e');
    // Windows: keep mpv's exact error in the app log (testers rarely have
    // anything else to send).
    if (Platform.isWindows) {
      AppLogger.instance.log(
        '[player] mpv error: $e · type='
        '${_openedLocalFile ? 'local file' : state.active?.container.name} '
        'started=$_startedThisSource',
        level: 'W',
      );
    }
    if (_softwareDecodeRetryInProgress) {
      if (isCurrentSoftwareDecoderRetry(
        retryGeneration: _softwareDecodeRetryGeneration ?? -1,
        currentGeneration: _gen,
      )) {
        _softwareDecodeRetryError ??= e;
      }
      return;
    }
    // A torrent local stream buffers/blips while pieces download — that's normal,
    // not a dead source. Never fail over: it would restart the torrent from
    // scratch (re-fetch metadata, wipe the cache) and churn native SessionManagers
    // until the app force-closes. mpv recovers on its own once the pieces land.
    // Windows: a torrent that has not shown a first frame yet and
    // gets a fatal mpv error (the local stream could not be read) moves on.
    final torrentOpenedAt = _desktopTorrentOpenedAt;
    if (_activeTorrentId != null &&
        _desktopTorrentSource != null &&
        _desktopTorrentGen == _gen &&
        torrentOpenedAt != null &&
        shouldLeaveDesktopTorrent(
          engineOn: Platform.isWindows,
          watching: true,
          started: _startedThisSource,
          error: e,
          harmless: isHarmlessPlaybackError(e),
          sinceOpen: DateTime.now().difference(torrentOpenedAt),
        )) {
      unawaited(_leaveDesktopTorrent('mpv error: $e'));
      return;
    }
    if (_activeTorrentId != null) return;
    // If THIS source is already playing (position advanced), the error is a
    // transient/secondary one (HLS segment blip, failed sub track) — ignore it.
    // Only a source that NEVER started is worth cycling away from.
    //
    // Windows exception: a "video host can't be reached" error (failed TCP
    // connection, -138, refused, unreachable, timed out, HTTP 403 / 404) on a
    // link that has not shown a picture or sound yet. Its clock may already
    // move (a resume position, subtitles on black), but nothing will ever
    // decode, so it is treated as a dead link and left at once below.
    final deadHost =
        Platform.isWindows &&
        _desktopAwaitingDecode &&
        player.platform is NativePlayer &&
        !isHarmlessPlaybackError(e) &&
        shouldFailOverDesktopDeadHost(
          isWindows: Platform.isWindows,
          awaitingDecode: _desktopAwaitingDecode,
          isLocalFile: _openedLocalFile,
          isTorrent: state.active != null && isTorrentUrl(state.active!.url),
          offline: BootConnectivity.instance.offline.value,
          error: e,
        );
    // Windows: a host error in the settle window right after an open is the
    // previous link's, arriving late (same rule as the mpv log path), so it
    // must not fail the link just opened.
    if (deadHost && !_desktopDeadHost.acceptsHostErrorAt(DateTime.now())) {
      return;
    }
    if (_startedThisSource && !deadHost) return;
    if (_recovering) return;
    if (deadHost) {
      AppLogger.instance.log(
        "[player] video host can't be reached and nothing has played yet: "
        'moving to the next link',
        level: 'W',
      );
    }
    // Anything else is fatal unless it is on the list below.
    //
    // This used to be the other way round: fail over only on four hardcoded
    // English phrases from libmpv, ignore everything else. Any wording those
    // four did not cover — a new mpv message, a codec complaint, an http error
    // phrased differently — was read as harmless, so a source that had never
    // played a single frame was never cycled away from and the screen simply
    // sat there. An unknown error on a stream that never started is not a
    // reason to do nothing; it is the definition of one worth leaving.
    //
    // The list is the genuinely harmless ones, and they are all about the
    // things AROUND the video rather than the video: an output device that
    // isn't there (the iOS Simulator has none), a subtitle track that failed
    // on its own, libass not finding a font. None of those mean the stream is
    // unplayable, and cycling sources would not fix any of them.
    if (isHarmlessPlaybackError(e)) return;
    final active = state.active;
    // A dead video host (Windows, see above) gets no second try of any kind:
    // the same host would only fail the same way again.
    final codecRetry =
        !deadHost &&
        active != null &&
        player.platform is NativePlayer &&
        shouldRetryWithSoftwareDecoder(
          // Windows: an online stream whose codec the GPU decoder rejects
          // also gets the one software retry before the player gives up on
          // the source, instead of hopping mirrors that carry the same codec.
          // Phones keep the retry for downloads only.
          isLocalFile: _openedLocalFile || Platform.isWindows,
          alreadyRetried: _softwareDecodeRetried,
          softwareDecoderSelected: sl<PlaybackPrefs>().videoDecoder == 'sw',
          error: e,
        );
    // Windows (plan item R2): any other fatal error before the first frame
    // gets the same single retry, with the safe profile. Phones: always false.
    final safeRetry =
        !deadHost &&
        !codecRetry &&
        active != null &&
        _desktopSafeRetryAllowed(active, timedOut: false);
    if (active != null && (codecRetry || safeRetry)) {
      await _runOneTimeRetry(active, safeProfile: safeRetry);
      return;
    }
    // A direct Aniyomi stream that failed on Cloudflare → swap to its hidden
    // proxy fallback (same quality) rather than cycling through other qualities.
    final act = state.active;
    if (!deadHost &&
        sourceId.startsWith('ani:') &&
        !_isProxiedStream &&
        act?.proxyUrl != null) {
      await _open(act!, seekTo: _lastPos, playUrlOverride: act.proxyUrl);
      return;
    }
    _recovering = true;
    // Windows: no connection means the mirrors are not dead, the network is.
    // Hopping through them only burns minutes and blames good sources, so go
    // straight to a downloaded copy of this episode, or wait for the
    // connection to return.
    if (Platform.isWindows &&
        BootConnectivity.instance.offline.value &&
        !_openedLocalFile) {
      final startGen = _gen;
      final onDisk = await _tryLocalDownloadFallback();
      if (!onDisk && startGen == _gen && !isClosed) _waitForConnection();
      _recovering = false;
      return;
    }
    final engineGen = _gen;
    if (onSourceFailure != null && await _tryOtherEngine()) {
      return;
    }
    if (isClosed || engineGen != _gen) {
      _recovering = false;
      return;
    }
    _tried.addAll(
      engineFallback?.blockedUrls(currentEpisode.url, _activeCategory) ?? {},
    );
    // close() bumps _gen precisely so continuations like this one bail instead
    // of firing into a disposed player. This was the one that never checked:
    // _tryNextSource awaits a whole re-resolve (seconds, in the logs), which is
    // plenty of time to back out, and the emit below then threw "Cannot emit
    // new states after calling close" — straight into Crashlytics.
    final gen = _gen;
    final failed = state.active;
    if (failed != null) _tried.add(failed.url);
    // Never re-try a source we've already attempted this episode (prevents the
    // A→B→A thrash cascade).
    var availableSources = state.sources;
    var next = failed == null
        ? null
        : pickPlaybackFallback(
            failed: failed,
            sources: availableSources,
            triedUrls: _tried,
            preferredQuality: _preferredQuality(),
          );
    // Providers may emit their first playable URL before sibling mirrors have
    // finished resolving. Give that SAME provider session a short bounded
    // window to publish another URL before escalating to another source.
    // Windows (plan item R5): also for players launched without a poller.
    Future<({List<VideoSource> sources, bool done})> Function()? read;
    if (next == null && failed != null) {
      final episodeUrl = _episodeUrl(currentEpisode);
      final pollSources = _pollSources;
      // Windows: the same cut-safe read the late-mirror poll uses, so a Z
      // Mode check here never starts a new search either.
      read = desktopLateMirrorsEnabled
          ? _desktopLateRead(episodeUrl, _activeCategory)
          : pollSources == null
          ? null
          : () => pollSources(episodeUrl);
    }
    if (next == null && failed != null && read != null) {
      availableSources = await collectLatePlaybackMirrors(
        initial: availableSources,
        poll: read,
        isStillCurrent: () => gen == _gen && !isClosed,
      );
      if (gen != _gen || isClosed) {
        _recovering = false;
        return;
      }
      if (desktopLateMirrorsEnabled) {
        // Windows: the background late-mirror poll may have added links
        // while this check ran. Keep those: start from the list as it is
        // now and only add what this check found on top of it.
        final seen = state.sources.map((s) => s.url).toSet();
        availableSources = [
          ...state.sources,
          ...availableSources.where((s) => seen.add(s.url)),
        ];
      }
      if (!_sameUrlOrder(availableSources, state.sources)) {
        emit(state.copyWith(sources: availableSources));
      }
      next = pickPlaybackFallback(
        failed: failed,
        sources: availableSources,
        triedUrls: _tried,
        preferredQuality: _preferredQuality(),
      );
    }
    if (next != null) {
      // Say so, the same way a stall failover already does. Silence here
      // looked identical to a frozen screen at the exact moment the player
      // was working hardest.
      _toast("That one didn't cut. Trying another source.");
      await _open(next, seekTo: _lastPos);
      _applyDefaultQuality(); // honor the quality pref on the fallback source too
    } else if (Platform.isWindows && await _tryDesktopFreshLinks(e, gen)) {
      // Windows (plan item R3): every mirror is used up and the failure
      // looked like an expired link, so the same source was asked once for
      // fresh links and one of them is now opening.
    } else if (!await _tryNextSource() && !await _tryLocalDownloadFallback()) {
      // Guarded, not returned: _recovering still has to drop, or a player that
      // outlives this (a newer open on the same cubit) can never recover again.
      if (gen == _gen) {
        // Stop the player before saying so.
        //
        // Left running, it fetches the NEXT piece of the stream that just
        // failed, fails on that too, and re-enters this whole path — about
        // once a second, for as long as the screen is open. A device log of
        // this shows 31 identical errors in 44 seconds behind a message that
        // had already given up. From the outside that is a frozen app: the
        // dialog is right there, and underneath the player is still grinding.
        //
        // Safe by construction: everything above has already established that
        // this source never produced a frame, that there is nothing left to
        // fail over to, and the user is about to be told so. "Try again"
        // re-opens the episode from scratch, which works on a stopped player.
        await _stopQuietly();
        // Windows: a dead video host says so plainly (see deadHost above).
        emit(
          state.copyWith(
            error: () => deadHost
                ? 'Nothing left to cut.\n'
                      '${appL10n.playerDeadHostUnreachable} Tap Try again, '
                      'or pick a different source.'
                : _deadEndMessage(),
          ),
        );
      }
    }
    _recovering = false;
  }

  /// Every mirror this SOURCE offered is dead. Ask the next source.
  ///
  /// `state.sources` only ever holds one source's links, so running out of
  /// them used to end playback outright — "every source failed (tried 1)" with
  /// twenty more sources sitting untouched, which is exactly what a dead CDN
  /// link looks like from here. The source resolved fine; its links just don't
  /// open.
  ///
  /// Only for Z Mode urls, where a resolver owns the source choice. A session
  /// launched against one specific source has no next source to go to.
  ///
  /// Returns true when something new is playing.
  /// Last resort once every online source has failed or stalled: play the
  /// downloaded copy of this exact episode from where playback was.
  ///
  /// Respects the "local download fallback" setting (auto / ask / off) and runs
  /// at most once per episode open. A brief buffering hiccup never gets here:
  /// it takes the stall watchdog plus every mirror and source hop first.
  /// Returns true when playback moved to the download.
  Future<bool> _tryLocalDownloadFallback() async {
    // Windows only: phone and TV keep their own dead-end handling.
    if (!Platform.isWindows) return false;
    final finder = _localDownloadFinder;
    final action = localFallbackAction(
      mode: sl<PlaybackPrefs>().localDownloadFallback,
      alreadyLocal: _openedLocalFile,
      alreadyTried: _triedLocalFallback,
      hasFinder: finder != null,
    );
    if (action == LocalFallbackAction.none) return false;
    _triedLocalFallback = true;
    final gen = _gen;
    try {
      final local = await finder!(currentEpisode);
      if (local == null || local.isEmpty || gen != _gen || isClosed) {
        return false;
      }
      if (action == LocalFallbackAction.ask) {
        final accepted = await (_confirmLocalFallback?.call() ?? Future.value(false));
        if (!accepted || gen != _gen || isClosed) return false;
      }
      // Stop any online sweep still feeding the old list before replacing it.
      await _cancelProgressive();
      _toast('Playing your downloaded copy.');
      emit(state.copyWith(sources: local, error: () => null));
      await _open(local.first, seekTo: _lastPos);
      return true;
    } catch (e) {
      debugPrint('[player] local download fallback failed: $e');
      return false;
    }
  }

  /// Called when playback stopped because the connection is gone and there is
  /// no downloaded copy to switch to. Tells the viewer, then reopens the same
  /// source from where it stopped as soon as the connection returns. Nothing is
  /// marked dead meanwhile, so the source that worked before still works.
  void _waitForConnection() {
    _toast("You're offline. Playback will resume when your connection returns.");
    if (_onlineListener != null) return;
    final gen = _gen;
    void listener() {
      if (BootConnectivity.instance.offline.value) return;
      BootConnectivity.instance.offline.removeListener(listener);
      _onlineListener = null;
      if (isClosed || gen != _gen || _openedLocalFile) return;
      final active = state.active;
      if (active == null) return;
      _tried.remove(active.url);
      unawaited(_open(active, seekTo: _lastPos));
    }

    _onlineListener = listener;
    BootConnectivity.instance.offline.addListener(listener);
  }

  /// The pending "reopen when online" listener, so [close] can detach it.
  VoidCallback? _onlineListener;

  Future<bool> _tryNextSource() async {
    // Offline there is no other source to find, and the attempt would mark the
    // current (good) source unplayable for the rest of the session.
    // Windows only.
    if (Platform.isWindows && BootConnectivity.instance.offline.value) {
      return false;
    }
    // Local-file playback never sweeps the network: a download that won't
    // open is reported as-is instead of hunting online mirrors for a file
    // the viewer asked to play offline.
    if (_openedLocalFile) {
      debugPrint(
        '[player] source failover · local file failed — not substituting '
        'a network source',
      );
      return false;
    }
    final url = showUrl;
    if (url == null ||
        !ZmodeIds.isZ(url) ||
        !sl.isRegistered<PlaybackResolver>()) {
      return false;
    }
    // A source the viewer pinned to this title by hand is a choice, not a
    // candidate. Hopping off it meant pinning AniKoto, watching its one link
    // fail, and having Netflix start instead with nothing said — the pin
    // looked ignored. The resolver already refuses to substitute for a pin
    // during its sweep; this is the same rule for the dead-link path, which
    // is where it actually bit.
    final canonical = ZmodeIds.parseShow(url);
    if (canonical != null && sl.isRegistered<SourceMatcher>()) {
      final pinned = sl<SourceMatcher>().pinnedSource(canonical);
      if (pinned != null) {
        debugPrint(
          '[player] source failover · $pinned is pinned by hand — not '
          'substituting another source',
        );
        return false;
      }
    }
    // Bounded. Each hop is a real scrape, and a library where nothing plays
    // should say so rather than walk thirty sources one dead link at a time.
    if (_sourceHops >= _maxSourceHops) {
      debugPrint('[player] source failover · stopping after $_sourceHops hops');
      return false;
    }
    final epUrl = _episodeUrl(currentEpisode);
    final gen = _gen;
    final resolver = sl<PlaybackResolver>();
    // The RESOLVED source, not [sourceId] — a Z Mode session's own id is
    // 'zm', and excluding that matches no candidate at all, so the next sweep
    // cheerfully returns the same dead source. Read before marking: marking
    // drops the winner this reads.
    final winner = resolver.resolvedSourceId(epUrl, category: _activeCategory);
    if (winner == null) return false;
    // Failover re-resolves and emits a fresh list: a progressive subscription
    // still feeding the old sweep would merge its dead links straight back.
    await _cancelProgressive();
    // Windows (plan item R5): the old source's late-mirror poll ends here,
    // before the new source's list is shown, so a read still running for
    // the dead source cannot add its links after the new list.
    _stopDesktopLatePoll();
    _sourceHops++;
    resolver.markSourceUnplayable(epUrl, winner, category: _activeCategory);
    _toast('That one didn\'t cut. Trying another source.');
    try {
      final resolved = await _resolveNoted(epUrl);
      if (gen != _gen) return true; // superseded; leaving is not a dead end
      final fresh = resolved.where((s) => !_tried.contains(s.url)).toList();
      if (fresh.isEmpty) return false;
      emit(state.copyWith(sources: resolved, error: () => null));
      final pick =
          _preferredSource(fresh) ??
          pickDefault(fresh, preferQuality: _preferredQuality());
      if (pick == null) return false;
      await _open(pick, seekTo: _lastPos);
      if (gen != _gen) return true;
      _buildQualityMenu(gen);
      _applyDefaultQuality();
      // Windows (plan item R5): collect the NEW source's late mirrors too,
      // so a later failure there also has more to try. Replaces any poll
      // still running for the old source.
      if (desktopLateMirrorsEnabled) unawaited(_pollForMoreSources(epUrl));
      return true;
    } catch (e) {
      // A sweep that finds nothing throws (EpisodeNotAvailable / NoSourceMatch)
      // — that is a dead end, not a crash.
      debugPrint('[player] source failover · no next source: $e');
      return false;
    }
  }

  /// [_resolveSources], plus a note on whether this source could produce any
  /// playable link for this title.
  ///
  /// This is the ONLY signal that catches the common way a source rots: search
  /// and the episode list keep working — the site is up, the pages parse — but
  /// the embed host moved and nothing playable comes out. Health recorded from
  /// search alone calls such a source perfectly healthy forever.
  ///
  /// Advisory only. It feeds the health screen; it never affects search order,
  /// never skips a source, and never removes anything.
  Future<List<VideoSource>> _resolveNoted(String epUrl) async {
    final sw = Stopwatch()..start();
    try {
      // Windows resolves every source (Stremio included) through
      // [_resolveSources]; the direct Stremio torrent path was Android only.
      final out = await _resolveSources(epUrl);
      sw.stop();
      debugPrint(
        '[player-timing] resolve ${sw.elapsedMilliseconds}ms (${out.length} links)',
      );
      _notePlayback(ok: out.isNotEmpty);
      return out;
    } catch (_) {
      sw.stop();
      debugPrint(
        '[player-timing] resolve FAILED after ${sw.elapsedMilliseconds}ms',
      );
      _notePlayback(ok: false);
      rethrow;
    }
  }

  void _notePlayback({required bool ok}) {
    final url = showUrl;
    // Z-Mode resolves across many sources behind one pseudo id, so an outcome
    // there says nothing about any particular source — attributing it would
    // convict whichever source happened to be asked last.
    if (url == null || url.isEmpty || ZmodeIds.isZ(url)) return;
    if (!sl.isRegistered<SourceHealthStore>()) return;
    // Keyed by TITLE: retrying one broken title must count once, not once per
    // attempt. Fire-and-forget — playback must never wait on bookkeeping.
    unawaited(
      sl<SourceHealthStore>()
          .recordPlayback(sourceId, url, ok: ok)
          .catchError((_) {}),
    );
  }

  /// Headline plus the plain fact, on the second line the error view styles
  /// separately. The joke never replaces the information: a viewer has to be
  /// able to tell a dead host from no connection.
  String _deadEndMessage() {
    final url = showUrl;
    final sources =
        url != null && ZmodeIds.isZ(url) && sl.isRegistered<PlaybackResolver>()
        // The source playing now is not in the excluded set yet.
        ? sl<PlaybackResolver>().unplayableCount(
                _episodeUrl(currentEpisode),
                category: _activeCategory,
              ) +
              1
        : 1;
    final links = _tried.length;
    return 'Nothing left to cut.\n'
        '${sources == 1 ? "1 source" : "$sources sources"} answered, but '
        '${links == 1 ? "its link" : "all $links links"} failed to open. '
        'Tap Try again, or pick a different source.';
  }

  Future<bool> _tryOtherEngine() async {
    final callback = onSourceFailure;
    final active = state.active;
    if (callback == null ||
        active == null ||
        active.isDrm ||
        _activeTorrentId != null) {
      return false;
    }
    try {
      final generation = _gen;
      final handled = await callback(
        active,
        _pendingResume > _lastPos ? _pendingResume : _lastPos,
      );
      if (handled && !isClosed && generation == _gen) {
        // Stop retries while the host unmounts this session.
        _gen++;
        _startTimer?.cancel();
        _neverStartedTimer?.cancel();
        await _stopQuietly();
      }
      return handled;
    } catch (error) {
      debugPrint('[player] alternate player unavailable: $error');
      return false;
    }
  }

  /// Windows only: watches the link [s] opened under generation [openGen]
  /// for "no picture and no sound" (see [DesktopSilentOpenWatch]). It covers
  /// the hole the never-started watchdog leaves: a link whose clock moved
  /// (a resume position reported at once, or subtitles running on black)
  /// but that never decoded video or audio. Only counts once the clock has
  /// moved, so a link that has not started at all is still the never-started
  /// watchdog's. Looks once a second for [kDesktopSilentWatchSpan], logs what
  /// mpv had, then fails over exactly like that watchdog. Phone and TV never
  /// arm it.
  ///
  /// It also holds [_desktopAwaitingDecode] (no resume saving while nothing
  /// has decoded) and gives a link up after mpv only logged a "video host
  /// can't be reached" line, still nothing decoded and its demuxer cache not
  /// growing for [kDesktopDeadHostGrace] ([kDesktopDeadHostSlowGrace] when the
  /// cache cannot be read), started or not, without a second try on that host.
  void _armDesktopSilentWatch(VideoSource s, int openGen) {
    _desktopSilentTimer?.cancel();
    _desktopSilentTimer = null;
    _desktopDeadHost.disarm();
    if (!Platform.isWindows || player.platform is! NativePlayer) return;
    if (_activeTorrentId != null || isTorrentUrl(s.url)) return;
    _desktopDeadHost.arm(DateTime.now());
    final watch = DesktopSilentOpenWatch();
    const step = Duration(seconds: 1);
    final started = DateTime.now();
    var busy = false;
    _desktopSilentTimer = Timer.periodic(step, (t) async {
      if (isClosed || openGen != _gen) {
        t.cancel();
        return;
      }
      if (DateTime.now().difference(started) > kDesktopSilentWatchSpan) {
        t.cancel();
        // Undecided after the whole span: stop holding resume saves, so a
        // link whose output could not be read still keeps its progress.
        if (!_recovering) _desktopDeadHost.decoded();
        return;
      }
      final hostError = _desktopDeadHost.hasLoggedError;
      // Not started yet: the never-started watchdog owns that case, unless
      // mpv already logged that the video host can't be reached.
      if (busy || _recovering) return;
      if (!_startedThisSource && !hostError) return;
      busy = true;
      try {
        final vo = await mpvStat('vo-configured');
        final ao = await mpvStat('audio-out-params/format');
        final cacheWait = await mpvStat('paused-for-cache');
        final seeking = await mpvStat('seeking');
        final cacheSecs = hostError
            ? double.tryParse(await mpvStat('demuxer-cache-duration') ?? '')
            : null;
        if (isClosed || openGen != _gen || !t.isActive) return;
        final decoded = vo == 'yes' || ao != null;
        if (decoded) {
          // A picture or sound came through: the link works.
          _desktopDeadHost.decoded();
          t.cancel();
          return;
        }
        // A logged host error gives the link up only while mpv is not making
        // progress (its demuxer cache not growing), so a slow but healthy
        // link with one timed-out segment or a 404 side resource keeps going.
        if (_desktopDeadHost.loggedErrorIsDead(
          now: DateTime.now(),
          cacheSeconds: cacheSecs,
        )) {
          t.cancel();
          if (_recovering) return;
          await _logDesktopSilentLink(
            s,
            "video host can't be reached and nothing decoded",
            watch.positionMoved,
          );
          if (isClosed || openGen != _gen) return;
          await _failoverToNext(
            deadEndReason: appL10n.playerDeadHostUnreachable,
            skipSafeRetry: true,
          );
          return;
        }
        if (!_startedThisSource) return;
        final verdict = watch.add(
          DesktopAvSample(
            opened: _lastDur > Duration.zero || _lastPos > Duration.zero,
            videoOut: vo == null ? null : vo == 'yes',
            audioOut: ao != null,
            playing: player.state.playing,
            buffering:
                player.state.buffering ||
                cacheWait == 'yes' ||
                seeking == 'yes',
            position: _lastPos,
          ),
          step,
        );
        if (verdict == DesktopSilentVerdict.keepWatching) return;
        t.cancel();
        if (verdict == DesktopSilentVerdict.healthy || _recovering) return;
        await _logDesktopSilentLink(
          s,
          'no video or audio for ${watch.silentFor.inSeconds}s after open',
          watch.positionMoved,
        );
        if (isClosed || openGen != _gen) return;
        await _failoverToNext(
          deadEndReason: appL10n.playerNoPictureOrSound,
        );
      } finally {
        busy = false;
      }
    });
  }

  /// Windows only: writes one app-log line on why link [s] was given up:
  /// [why], the stream type, header names, decoder, what mpv had selected
  /// and its last error lines ([describeSilentLink]). Never logs the URL.
  Future<void> _logDesktopSilentLink(
    VideoSource s,
    String why,
    bool positionMoved,
  ) async {
    try {
      // Copy the error lines before the mpv reads below, so a reopen that
      // clears them while those reads run cannot empty this link's line.
      final errors = [..._desktopErrorLog, ..._desktopSilentErrors];
      final line = describeSilentLink(
        why: why,
        streamType: _openedLocalFile ? 'local file' : s.container.name,
        headerNames: s.headers?.keys ?? const <String>[],
        decoderPref: sl<PlaybackPrefs>().videoDecoder,
        hwdecCurrent: await mpvStat('hwdec-current'),
        videoCodec: await mpvStat('video-codec'),
        audioCodec: await mpvStat('audio-codec-name'),
        vid: await mpvStat('vid'),
        aid: await mpvStat('aid'),
        positionMoved: positionMoved,
        mpvErrors: errors,
      );
      AppLogger.instance.log(line, level: 'W');
    } catch (_) {}
  }

  /// Recover a source that never started; ordinary buffering stays put.
  /// [deadEndReason], when given, replaces the "Every server stalled." line
  /// of the message shown once nothing is left to try. [skipSafeRetry] (Windows,
  /// a video host that can't be reached) moves on without the safe second try.
  Future<void> _failoverToNext({
    String? deadEndReason,
    bool skipSafeRetry = false,
  }) async {
    if (_recovering) return;
    // Windows (plan item R2): a link that produced no frame within the start
    // window gets the one safe second try, but only when no other mirror is
    // left (a silent link usually stays silent; the next mirror is the better
    // bet). Phones: never.
    final silent = state.active;
    if (!skipSafeRetry &&
        silent != null &&
        _desktopSafeRetryAllowed(silent, timedOut: true)) {
      await _runOneTimeRetry(silent, safeProfile: true);
      return;
    }
    _recovering = true;
    // Windows: no connection means the mirrors are not dead, the network is.
    // Hopping through them only burns minutes and blames good sources, so go
    // straight to a downloaded copy of this episode, or wait for the
    // connection to return.
    if (Platform.isWindows &&
        BootConnectivity.instance.offline.value &&
        !_openedLocalFile) {
      final startGen = _gen;
      final onDisk = await _tryLocalDownloadFallback();
      if (!onDisk && startGen == _gen && !isClosed) _waitForConnection();
      _recovering = false;
      return;
    }
    final engineGen = _gen;
    if (onSourceFailure != null && await _tryOtherEngine()) {
      return;
    }
    if (isClosed || engineGen != _gen) {
      _recovering = false;
      return;
    }
    _tried.addAll(
      engineFallback?.blockedUrls(currentEpisode.url, _activeCategory) ?? {},
    );
    final dead = state.active;
    if (dead != null) _tried.add(dead.url);
    final remaining = state.sources
        .where((s) => !_tried.contains(s.url))
        .toList();
    final next = pickDefault(
      remaining,
      prefer: dead?.kind ?? AudioKind.sub,
      preferQuality: _preferredQuality(),
    );
    if (next != null) {
      _toast('Switching server…');
      await _open(next, seekTo: _lastPos);
      _applyDefaultQuality();
    } else {
      // Every mirror failed to start — the cached resolution is likely
      // dead/expired, so drop it so the user's "retry" re-scrapes fresh links
      // instead of replaying the same dead cache.
      sl<SourceRepository>().invalidateSources(
        _episodeUrl(currentEpisode),
        sourceId: sourceId,
      );
      // Windows (plan item R3): an HTTP 403 often reaches only mpv's log, not
      // its error stream, so the link just stalls until this watchdog. When
      // those log lines read like an expired link, ask the same source once
      // per episode for fresh links (15 s cap) before moving to the next one.
      final stallGen = _gen;
      if (Platform.isWindows && await _tryDesktopFreshLinks('', stallGen)) {
        // A fresh link is opening (or a newer open took over).
      } else if (
          // A source whose every mirror stalls is as unplayable as one whose
          // links 404 — same fallthrough to the next source as before.
          !await _tryNextSource() &&
          !await _tryLocalDownloadFallback()) {
        // Same reason as the dead end above: a stalled player left running
        // keeps retrying behind the message.
        await _stopQuietly();
        emit(
          state.copyWith(
            error: () => deadEndReason == null
                ? 'Nothing left to cut.\n'
                      'Every server stalled. Tap Try again, or pick a '
                      'different source.'
                : 'Nothing left to cut.\n'
                      '$deadEndReason Tap Try again, or pick a '
                      'different source.',
          ),
        );
      }
    }
    _recovering = false;
  }

  /// Windows only (plan item R2): whether [active], which failed before its
  /// first frame, may get the one safe second try. [timedOut] is true for the
  /// no-frame watchdog, false for an mpv error. The rules themselves live in
  /// [shouldDesktopSafeRetry]; this only gathers the player's facts.
  bool _desktopSafeRetryAllowed(VideoSource active, {required bool timedOut}) {
    if (!Platform.isWindows || player.platform is! NativePlayer) return false;
    final otherMirrorLeft = state.sources.any(
      (x) => x.url != active.url && !_tried.contains(x.url),
    );
    return shouldDesktopSafeRetry(
      isWindows: true,
      alreadyRetried: _softwareDecodeRetried,
      startedThisSource: _startedThisSource,
      isLocalFile: _openedLocalFile,
      isTorrent: _activeTorrentId != null || isTorrentUrl(active.url),
      isDrm: active.isDrm,
      offline: BootConnectivity.instance.offline.value,
      proxied: _isProxiedStream,
      // An Aniyomi link with a hidden proxy copy tries that copy first.
      proxySwapPending:
          sourceId.startsWith('ani:') &&
          !_isProxiedStream &&
          active.proxyUrl != null,
      timedOut: timedOut,
      otherMirrorLeft: otherMirrorLeft,
    );
  }

  /// Reopens [active] once with the software decoder, at the live position.
  ///
  /// Shared by the codec retry (every platform, unchanged) and the Windows
  /// safe second try ([safeProfile] true: also no audio trimming, plain
  /// demuxer options and a 15 s start window). [_softwareDecodeRetried] stays
  /// set until a different link opens, so each link is retried at most once
  /// and this can never loop. An error the retry hits while opening is
  /// handled afterwards, which then moves on to the next mirror.
  Future<void> _runOneTimeRetry(
    VideoSource active, {
    required bool safeProfile,
  }) async {
    _softwareDecodeRetried = true;
    final retryGen = ++_gen;
    _softwareDecodeRetryGeneration = retryGen;
    _softwareDecodeRetryInProgress = true;
    _softwareDecodeRetryError = null;
    _recovering = true;
    _neverStartedTimer?.cancel();
    if (safeProfile) {
      AppLogger.instance.log(
        '[player] safe second try for a link that did not start',
      );
      _toast("That link didn't start. Trying it once more.");
    } else {
      // Translated text (same English wording as before).
      _toast(
        Platform.isWindows
            ? appL10n.playerHardwareDecodeRetrying
            : 'Hardware decoding failed. Retrying in software.',
      );
    }
    try {
      await _open(
        active,
        seekTo: _lastPos,
        gen: retryGen,
        softwareDecodeRetry: true,
        desktopSafeProfile: safeProfile,
      );
    } catch (error) {
      _softwareDecodeRetryError = 'Software decoder retry failed: $error';
    } finally {
      if (_softwareDecodeRetryGeneration == retryGen &&
          isCurrentSoftwareDecoderRetry(
            retryGeneration: retryGen,
            currentGeneration: _gen,
          )) {
        _softwareDecodeRetryInProgress = false;
        _softwareDecodeRetryGeneration = null;
        _recovering = false;
      }
    }
    if (!isCurrentSoftwareDecoderRetry(
          retryGeneration: retryGen,
          currentGeneration: _gen,
        ) ||
        isClosed) {
      return;
    }
    final retryError = _softwareDecodeRetryError;
    _softwareDecodeRetryError = null;
    if (retryError != null && !isClosed) {
      await _onPlaybackError(retryError);
    }
  }

  /// Windows only (plan item R3): every mirror of this source failed and the
  /// failure [error] (or mpv's error log for the link) reads like an expired
  /// link (403 / 410 / "expired"). Like the phone, ask the SAME source once
  /// per episode for fresh links (a full scrape, not the quick one, capped at
  /// 15 s) and play the first link not tried yet.
  ///
  /// Returns true when a fresh link is opening (or a newer open took over),
  /// false to carry on with the next source as before.
  Future<bool> _tryDesktopFreshLinks(String error, int gen) async {
    final active = state.active;
    if (!shouldTryFreshLinks(
      isWindows: Platform.isWindows,
      alreadyTried: _freshLinksTried,
      // Only called once no mirror is left (see [_onPlaybackError]).
      mirrorsLeft: false,
      isLocalFile: _openedLocalFile,
      isTorrent:
          _activeTorrentId != null ||
          (active != null && isTorrentUrl(active.url)),
      offline: BootConnectivity.instance.offline.value,
      looksExpired: looksLikeExpiredLink(
        error: error,
        logLines: _desktopErrorLog,
      ),
    )) {
      return false;
    }
    _freshLinksTried = true;
    final epUrl = _episodeUrl(currentEpisode);
    final url = showUrl;
    final zmode =
        url != null && ZmodeIds.isZ(url) && sl.isRegistered<PlaybackResolver>();
    // Z Mode: the source that actually played, not the session's 'zm' id.
    final from = zmode
        ? sl<PlaybackResolver>().resolvedSourceId(
            epUrl,
            category: _activeCategory,
          )
        : sourceId;
    if (from == null || from.isEmpty) return false;
    AppLogger.instance.log(
      '[player] links look expired · asking $from once for fresh links',
    );
    _toast('That link expired. Getting fresh links…');
    List<VideoSource> fresh;
    try {
      final ask = zmode
          ? sl<PlaybackResolver>().sourcesFrom(
              epUrl,
              from,
              fast: false,
              category: _activeCategory,
            )
          : sl<SourceRepository>().sources(epUrl, sourceId: from, fast: false);
      fresh = await ask.timeout(kDesktopFreshLinksCap);
    } catch (e) {
      // Over the cap, or the scrape failed: move on to the next source.
      debugPrint('[player] fresh links · none: $e');
      return false;
    }
    if (gen != _gen || isClosed) return true; // a newer open took over
    final pick = firstUntriedLink<VideoSource>(fresh, _tried, (s) => s.url);
    if (pick == null) {
      debugPrint('[player] fresh links · only links already tried');
      return false;
    }
    // Same order as [_tryNextSource]: stop a progressive sweep still feeding
    // the old list first, or it would merge the expired links straight back.
    await _cancelProgressive();
    if (gen != _gen || isClosed) return true;
    // R5: the fresh list replaces the old one on purpose; a late-mirror poll
    // still running must not add the old links back on top of it.
    _stopDesktopLatePoll();
    emit(state.copyWith(sources: fresh, error: () => null));
    final openGen = ++_gen;
    await _open(pick, seekTo: _lastPos, gen: openGen);
    // Rebuild the quality menu from the fresh list: the old one still points
    // at the expired master, so picking a quality would reopen the dead link.
    if (openGen == _gen && !isClosed) {
      _buildQualityMenu(openGen);
      _applyDefaultQuality();
    }
    return true;
  }

  /// Windows only (plan item P5): when the video's length [duration] is known
  /// and the resume [target] sits at or within 5 s of it, start from 0 and
  /// save the mark as 0, once per open. Returns true when it did that (or had
  /// already done it for this open).
  ///
  /// A saved `.ts` download is skipped: mpv only estimates its length, and a
  /// guess must never erase a valid mark.
  bool _desktopResetEndMark(Duration target, Duration duration) {
    if (!Platform.isWindows) return false;
    if (_endMarkResetGen == _gen) return true;
    // Only a SAVED mark is reset; a switch near the end reopens at the live
    // position and must keep it (see [isSavedResumeTarget]).
    if (!isSavedResumeTarget(
      target: target,
      savedMark: _desktopSavedMark,
      pending: _pendingResume,
    )) {
      return false;
    }
    final activeUrl = state.active?.url.toLowerCase() ?? '';
    final trusted = !(_openedLocalFile && activeUrl.endsWith('.ts'));
    if (!resumeMarkAtOrPastEnd(
      target: target,
      duration: duration,
      durationTrusted: trusted,
    )) {
      return false;
    }
    _endMarkResetGen = _gen;
    _pendingResume = Duration.zero;
    AppLogger.instance.log(
      '[resume] mark ${target.inSeconds}s is at the end of '
      '${duration.inSeconds}s · starting from 0',
    );
    unawaited(player.seek(Duration.zero).catchError((_) {}));
    unawaited(
      resume
          .save(sourceId, _showKey, currentEpisode.id, Duration.zero, duration)
          .catchError((_) {}),
    );
    return true;
  }

  /// Re-seek shortly after open if the stream ignored Media.start (position is
  /// still near 0 instead of the resume target). Retries a couple of times to
  /// catch slow-loading sources.
  /// Heal a corrupted/unreachable resume mark: if a resume-open never produces
  /// real playback (position stuck near 0 well after open — e.g. the mark points
  /// past a stalling deep-seek), abandon the resume, restart from 0, and reset
  /// the bad mark so the title plays instead of freezing forever.
  Future<void> _resumeWatchdog(int g) async {
    // Merge glue: Windows keeps our conservative watchdog (a slow seek must
    // never erase a valid resume mark); other platforms keep upstream's
    // frozen-resume reset with its Stremio guard.
    if (Platform.isWindows) {
      await Future.delayed(const Duration(seconds: 30));
      if (g != _gen || _pendingResume <= Duration.zero || !player.state.playing)
        return;
      // A slow range request or paused video must never erase a valid resume
      // mark. Keep the target; retry when seeking becomes possible.
      final duration = player.state.duration;
      if (duration > _pendingResume &&
          !resumeSeekLanded(
            position: player.state.position,
            target: _pendingResume,
          )) {
        await player.seek(_pendingResume);
      }
      return;
    }
    await Future.delayed(const Duration(seconds: 15));
    if (g != _gen) return;
    final before = _lastPos;
    final wasPlaying = _playing;
    final pauseEpoch = _resumePauseEpoch;
    await Future.delayed(const Duration(seconds: 4));
    if (g != _gen) return;
    if (sourceId == stremioSourceId &&
        !shouldResetStremioResume(
          playingThroughout:
              wasPlaying && _playing && pauseEpoch == _resumePauseEpoch,
          position: _lastPos,
          target: _pendingResume,
        )) {
      return;
    }
    // Position hasn't advanced in 4s → playback is frozen (the resume seek
    // stalled on a deep / corrupted-mark target the host can't serve). Abandon
    // the resume, restart from 0, and reset the bad mark so the title plays.
    if ((_lastPos - before).abs() < const Duration(milliseconds: 600)) {
      _pendingResume = Duration.zero;
      await player.seek(Duration.zero);
      await resume.save(
        sourceId,
        _showKey,
        currentEpisode.id,
        Duration.zero,
        _lastDur,
      );
    }
  }

  Future<void> _verifyResume(Duration target, int g) async {
    final initialUserSeek = _userSeekMs;
    // A seek issued while the stream is still buffering at position 0 is
    // silently dropped, so a fixed 3-try window often expires before slow
    // sources (remote MP4s) start producing frames — and the user lands at 0.
    // Poll for up to ~12s (Windows: ~60s) and only seek ONCE the player is
    // actually playing (a real position or a known duration), retrying until
    // it sticks.
    final windows = Platform.isWindows;
    final attempts = windows ? 80 : 20;
    for (var attempt = 0; attempt < attempts; attempt++) {
      await Future.delayed(const Duration(milliseconds: 750));
      if (g != _gen) return; // a newer open superseded this
      // Windows: a user seek or a closed player also ends the wait.
      if (windows && (isClosed || _userSeekMs != initialUserSeek)) return;
      final pos = player.state.position;
      // Windows: within a keyframe of the target counts as reached.
      // Demanding an exact landing re-seeked a sparse-keyframe .ts forever
      // (the looping clip).
      final reached = windows
          ? resumeSeekLanded(position: pos, target: target)
          : (pos - target).abs() <= const Duration(seconds: 8);
      if (reached) return;
      // Seeking needs a KNOWN duration: remote MP4s (file hosts) report
      // duration only after mpv reads the moov atom, and a seek issued before
      // then is clamped to 0 — the "always starts from 0" bug. Wait for it.
      final dur = player.state.duration;
      // Windows (plan item P5): a mark at or within 5 s of the known end is
      // not a place to resume. Start from 0 and reset the mark (once per
      // open; the duration listener may already have done it) instead of
      // waiting here for a seek that can never help. A mark that is simply
      // slow to reach is untouched (see [_resumeWatchdog]).
      if (Platform.isWindows &&
          (_endMarkResetGen == g || _desktopResetEndMark(target, dur))) {
        return;
      }
      if (dur > Duration.zero && target < dur) await player.seek(target);
    }
  }

  /// Filler episode numbers from Tenrai. Source flags are available immediately.
  final ValueNotifier<Set<int>> fillerEpisodes = ValueNotifier(const {});
  Set<int> get _fillerEps => fillerEpisodes.value;

  void _ensureFiller() {
    final id = malId;
    if (id == null) return;
    FillerService.instance.fillerEpisodes(id).then((s) {
      if (!isClosed) fillerEpisodes.value = s;
    });
  }

  /// Whether the episode at [index] is filler, by its episode number.
  bool isFillerAt(int index) {
    if (index < 0 || index >= episodes.length) return false;
    return isFillerEpisode(episodes[index], _fillerEps);
  }

  /// Advance to the next episode. When "Auto-skip filler" is on, jumps past
  /// consecutive filler episodes — but never strands the user (if everything
  /// left is filler, it just plays the next one). Same rule for autoplay and
  /// the Next button; pick an episode from the list to still watch filler.
  /// Whether there is a next episode worth offering.
  ///
  /// Not just "is there another entry": an episode the catalogue lists but no
  /// source has yet (an airing show's next one) is not something Next should
  /// point at. Every Next affordance in the player reads this, so the button,
  /// the outro pill, the Up-next card and autoplay all agree.
  bool get hasPlayableNext =>
      nextAutoplayIndex(
        currentIndex: state.currentIndex,
        episodes: episodes,
        fillerEps: _fillerEps,
        autoSkipFiller: sl<PlaybackPrefs>().autoSkipFiller,
      ) !=
      null;

  Future<void> playNext({bool auto = false}) async {
    final target = nextAutoplayIndex(
      currentIndex: state.currentIndex,
      episodes: episodes,
      fillerEps: _fillerEps,
      autoSkipFiller: sl<PlaybackPrefs>().autoSkipFiller,
    );
    if (target == null) return;
    // Auto binge keeps over-budget cooldowns (avoid re-paying a slow source).
    // A manual Next is the same intent as tapping an episode — try again.
    await openEpisode(target, resetSourceCooldowns: !auto);
  }

  Future<void> playPrevious() async {
    if (state.currentIndex > 0) {
      await openEpisode(state.currentIndex - 1);
    }
  }

  // ── Windows keyboard actions (player-5) ───────────────────────────────────

  /// Speeds the [ and ] keys step through.
  static const keyboardSpeeds = [
    0.25,
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
    2.5,
    3.0,
    4.0,
  ];

  /// One speed step slower (-1) or faster (+1); returns the new rate. The
  /// choice is remembered like a pick from the speed menu.
  double stepSpeed(int direction) {
    final rate = player.state.rate;
    double next;
    if (direction > 0) {
      next = keyboardSpeeds.firstWhere(
        (r) => r > rate + 0.01,
        orElse: () => keyboardSpeeds.last,
      );
    } else {
      next = keyboardSpeeds.lastWhere(
        (r) => r < rate - 0.01,
        orElse: () => keyboardSpeeds.first,
      );
    }
    setRateRemembered(next);
    return next;
  }

  /// S: skips the intro / ending / recap under the playhead. Returns false
  /// when there is nothing to skip right now.
  bool skipCurrentInterval() {
    final pos = _lastPos;
    for (final iv in _skips) {
      if (pos >= iv.start && pos < iv.end - const Duration(seconds: 1)) {
        seekTo(iv.end);
        return true;
      }
    }
    return false;
  }

  /// 0-9: jumps to [fraction] (0.0 … 0.9) of the episode.
  void jumpToFraction(double fraction) {
    final dur = _lastDur > Duration.zero ? _lastDur : player.state.duration;
    if (dur <= Duration.zero) return;
    seekTo(dur * fraction.clamp(0.0, 1.0));
  }

  /// , and .: one frame back (-1) / forward (+1). Only while paused, so a
  /// stray press never freezes a playing video. Returns whether it stepped.
  Future<bool> frameStep(int direction) async {
    if (_isRoomViewer || player.state.playing) return false;
    final p = player.platform;
    if (p is! NativePlayer) return false;
    try {
      await p.command([direction < 0 ? 'frame-back-step' : 'frame-step']);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// G and H move subtitles by this much per press.
  static const subtitleDelayStep = Duration(milliseconds: 100);

  /// G (-1): subtitles earlier; H (+1): later. Returns the new delay.
  Duration nudgeSubtitleDelay(int direction) {
    final next = subtitleDelay + subtitleDelayStep * direction.sign;
    unawaited(setSubtitleDelay(next));
    return next;
  }

  // The subtitle track C turns back on (the one showing before it was hidden).
  SubtitleTrack? _subtitleBeforeHide;

  /// C: subtitles on / off for this session (does not change the saved
  /// subtitle preference). Returns true when subtitles are now on.
  Future<bool> toggleSubtitles() async {
    final current = player.state.track.subtitle;
    if (current.id != 'no') {
      _subtitleBeforeHide = current;
      await _applyManualSubtitle(
        () => player.setSubtitleTrack(SubtitleTrack.no()),
        trackId: 'no',
      );
      return false;
    }
    // Back on: the track from before, else the first real one available.
    var back = _subtitleBeforeHide;
    if (back == null || back.id == 'no' || back.id == 'auto') {
      final real = player.state.tracks.subtitle
          .where((t) => t.id != 'no' && t.id != 'auto')
          .toList();
      back = real.isEmpty ? null : real.first;
    }
    if (back == null) return false;
    final track = back;
    await _applyManualSubtitle(
      () => player.setSubtitleTrack(track),
      trackId: track.id,
    );
    return true;
  }

  // ── Windows media overlay + taskbar buttons (player-10) ───────────────────
  // The player that currently owns the Windows media overlay. Only one at a
  // time: a newer player takes over, and only the owner clears it on close.
  static PlayerCubit? _desktopMediaOwner;
  StreamSubscription<DesktopMediaCommand>? _desktopMediaSub;
  Timer? _desktopMediaTimer;

  /// Called for the media Stop button / key. The player screen sets it to
  /// leave the player; null just pauses.
  VoidCallback? onDesktopMediaStop;

  /// Starts showing this player in the Windows media overlay and the taskbar
  /// thumbnail buttons, and listens for their commands. Windows only; never
  /// for a peek preview.
  void _attachDesktopMedia() {
    if (defaultTargetPlatform != TargetPlatform.windows || peek) return;
    final previous = _desktopMediaOwner;
    if (previous != null && previous != this) previous._detachDesktopMedia();
    _desktopMediaOwner = this;
    _desktopMediaSub = DesktopNative.mediaCommands.listen(
      _onDesktopMediaCommand,
    );
    // Play state, duration and episode changes refresh the overlay at once;
    // the timer keeps its timeline roughly in step while playing.
    _subs.add(player.stream.playing.listen((_) => _pushDesktopMedia()));
    _subs.add(player.stream.duration.listen((_) => _pushDesktopMedia()));
    _subs.add(
      stream
          .map((s) => s.currentIndex)
          .distinct()
          .listen((_) => _pushDesktopMedia()),
    );
    _desktopMediaTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (player.state.playing) _pushDesktopMedia();
    });
    _pushDesktopMedia();
  }

  /// Stops listening; clears the overlay and thumbnail buttons when this
  /// player still owns them.
  void _detachDesktopMedia() {
    _desktopMediaSub?.cancel();
    _desktopMediaSub = null;
    _desktopMediaTimer?.cancel();
    _desktopMediaTimer = null;
    if (_desktopMediaOwner != this) return;
    _desktopMediaOwner = null;
    unawaited(DesktopNative.clearMediaSession());
    unawaited(DesktopNative.setThumbButtons(visible: false));
  }

  /// Sends the current episode, play state and position to Windows.
  void _pushDesktopMedia({Duration? position}) {
    if (_desktopMediaOwner != this || isClosed) return;
    if (episodes.isEmpty) return;
    final ep = currentEpisode;
    final playing = player.state.playing;
    final canNext = hasPlayableNext;
    final canPrevious = state.currentIndex > 0;
    final number = ep.number;
    final title = ep.title.trim().isNotEmpty
        ? ep.title.trim()
        : (number != null
              ? appL10n.episodeNumberLabel('${number == number.truncateToDouble() ? number.toInt() : number}')
              : (showTitle ?? 'Zangetsu'));
    final art = (ep.thumbnail?.isNotEmpty ?? false) ? ep.thumbnail : cover;
    final dur = _lastDur > Duration.zero ? _lastDur : player.state.duration;
    unawaited(
      DesktopNative.updateMediaSession(
        DesktopMediaInfo(
          title: title,
          subtitle: showTitle,
          artworkUrl: (art?.startsWith('http') ?? false) ? art : null,
          playing: playing,
          position: position ?? _lastPos,
          duration: dur > Duration.zero ? dur : null,
          canNext: canNext,
          canPrevious: canPrevious,
        ),
      ),
    );
    unawaited(
      DesktopNative.setThumbButtons(
        visible: true,
        playing: playing,
        canPrevious: canPrevious,
        canNext: canNext,
      ),
    );
  }

  /// Runs a command from the overlay, a thumbnail button or a media key.
  /// The same key press may already have been handled as a focused key
  /// event (see DesktopPlayerInput); [DesktopMediaKeyDedupe] drops the copy.
  @visibleForTesting
  void debugDesktopMediaCommand(DesktopMediaCommand command) =>
      _onDesktopMediaCommand(command);

  /// Windows: acts on one media overlay / taskbar / media key command.
  void _onDesktopMediaCommand(DesktopMediaCommand command) {
    if (isClosed || _desktopMediaOwner != this) return;
    final bucket = DesktopMediaKeyDedupe.actionFor(command.kind);
    if (bucket != null && !DesktopMediaKeyDedupe.claim(bucket)) return;
    switch (command.kind) {
      case DesktopMediaCommandKind.play:
        if (!player.state.playing) togglePlay();
      case DesktopMediaCommandKind.pause:
        if (player.state.playing) togglePlay();
      case DesktopMediaCommandKind.toggle:
        togglePlay();
      case DesktopMediaCommandKind.next:
        unawaited(playNext());
      case DesktopMediaCommandKind.previous:
        unawaited(playPrevious());
      case DesktopMediaCommandKind.stop:
        final stop = onDesktopMediaStop;
        if (stop != null) {
          stop();
        } else if (player.state.playing) {
          togglePlay();
        }
      case DesktopMediaCommandKind.seek:
        final to = command.position;
        if (to != null) seekTo(to);
    }
  }

  // ── Accurate skip times (AniSkip, anime only) ─────────────────────────────
  List<SkipInterval> _skips = const [];
  int _skipsForIndex = -1;
  // Next-episode prefetch fires once per current episode, near the end, so the
  // following episode's stream is already resolved when binge-advancing. Tracks
  // the index it fired for so it re-arms whenever the episode/index changes.
  int _prefetchedNextForIndex = -1;
  List<SkipInterval> get currentSkips => _skips;

  /// Interval starts (ms) already auto-skipped for the current episode.
  final Set<int> _autoSkipped = <int>{};

  /// Auto-skip the opening / ending when the user has opted in. Called on every
  /// position tick, so it bails on the cheap checks first — the vast majority of
  /// playback has no skip data at all.
  ///
  /// Routed through [seekTo] rather than `player.seek` so it drops the resume
  /// floor, moves the glitch-guard baseline (otherwise the jump reads as a bad
  /// forward seek and progress never persists), and — in a watch party — the
  /// host's skip carries to the viewers instead of desyncing them.
  void _maybeAutoSkip(Duration pos) {
    if (_skips.isEmpty || _isRoomViewer) return;
    // A resume seek still in flight means the player is briefly reporting ~0,
    // which sits inside the opening. Skipping there would fire seekTo, drop the
    // resume floor, and strand the user at the end of the OP instead of where
    // they actually left off. Wait for the resume to land.
    if (_pendingResume > Duration.zero) return;
    final prefs = sl<PlaybackPrefs>();
    final op = prefs.autoSkipOp;
    final ed = prefs.autoSkipEd;
    final recap = prefs.autoSkipRecap;
    if (!op && !ed && !recap) return;
    final iv = autoSkipAt(
      _skips,
      pos,
      op: op,
      ed: ed,
      recap: recap,
      fired: _autoSkipped,
    );
    if (iv == null) return;
    _autoSkipped.add(iv.start.inMilliseconds);
    seekTo(iv.end);
  }

  Future<void> _fetchSkips(int index, Duration dur) async {
    // Windows keeps its own skip-time fetch: always looked up by title and
    // episode (no IntroDB, not gated on the skip preferences, so the seek-bar
    // markers still show with auto-skip off), with the download manifest as
    // the fallback.
    if (Platform.isWindows) return _fetchSkipsWindows(index, dur);
    _skips = const [];
    final ep = episodes[index];
    try {
      final prefs = sl<PlaybackPrefs>();
      if (!prefs.skipIntro &&
          !prefs.autoSkipOp &&
          !prefs.autoSkipEd &&
          !prefs.autoSkipRecap) {
        return;
      }
      final service = sl<SkipService>();
      final useIntroDb =
          scrobbleTitle == null &&
          malId == null &&
          (imdbId != null || tmdbId != null);
      List<SkipInterval> skips;
      if (useIntroDb) {
        skips = await service.introDbTimes(
          imdbId: imdbId,
          tmdbId: tmdbId,
          isTv: tmdbIsTv,
          season: ep.season,
          episode: ep.number,
          duration: dur,
        );
      } else {
        final title = showTitle;
        final number = ep.number?.toInt();
        if (title == null || title.isEmpty || number == null) return;
        skips = await service.skipTimes(
          title: title,
          episode: number,
          duration: dur,
        );
      }
      if (!isClosed &&
          index == state.currentIndex &&
          index < episodes.length &&
          identical(episodes[index], ep)) {
        _skips = skips;
      }
    } catch (_) {}
  }

  /// Windows skip-time fetch for episode [index] of length [dur]: the
  /// title/episode lookup, then the times stored in the download's folder
  /// manifest when nothing else had them.
  Future<void> _fetchSkipsWindows(int index, Duration dur) async {
    _skips = const [];
    final ep = episodes[index];
    final num = ep.number?.toInt();
    final title = showTitle;
    if (num == null || title == null || title.isEmpty) return;
    try {
      var s = await sl<SkipService>().skipTimes(
        title: title,
        episode: num,
        duration: dur,
      );
      // A download carries its own times in its folder's metadata file (also
      // when the folder came from another PC); use them when nothing else did.
      if (s.isEmpty && isLocalMedia) {
        s = await _skipsFromManifest(state.active!.url);
        if (s.isNotEmpty) {
          unawaited(sl<SkipService>().rememberSkipTimes(title, num, s));
        }
      }
      if (!isClosed && index == state.currentIndex) _skips = s;
    } catch (_) {}
  }

  /// Skip times stored for [mediaPath] in the nearest `.zangetsu` manifest
  /// (the show folder, or the one above a season folder).
  Future<List<SkipInterval>> _skipsFromManifest(String mediaPath) async {
    final path = mediaPath.startsWith('file:')
        ? Uri.parse(mediaPath).toFilePath()
        : mediaPath;
    final name = p.basename(path);
    var dir = File(path).parent;
    final store = FolderManifestStore();
    for (var up = 0; up < 3; up++) {
      final manifest = await store.read(dir);
      if (manifest != null) {
        for (final e in manifest.episodes) {
          if (p.basename(e.file) == name && e.skips.isNotEmpty) return e.skips;
        }
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return const [];
  }

  // ── Subtitle / audio sync (delay offsets, applied via mpv) ────────────────
  Duration subtitleDelay = Duration.zero;
  Duration audioDelay = Duration.zero;

  // Aniyomi-style two-tap subtitle sync. Kept on the controller (not the sheet)
  // so a capture survives closing the sheet — the user taps "Voice heard", shuts
  // the sheet to watch, then reopens to tap "Subtitle seen". Playback position
  // (ms) at each tap; the applied delay adjustment is voice − text.
  int? subSyncVoiceMs;
  int? subSyncTextMs;

  /// Record a sync tap at the current playback position. When both points are
  /// set, folds `voice − text` into [subtitleDelay] and returns that delta (ms);
  /// otherwise returns null (one point captured, waiting for the other).
  int? captureSubSync(bool voice) {
    final pos = player.state.position.inMilliseconds;
    if (voice) {
      subSyncVoiceMs = pos;
    } else {
      subSyncTextMs = pos;
    }
    if (subSyncVoiceMs != null && subSyncTextMs != null) {
      final delta = subSyncVoiceMs! - subSyncTextMs!;
      subSyncVoiceMs = null;
      subSyncTextMs = null;
      final ms = (subtitleDelay.inMilliseconds + delta).clamp(-30000, 30000);
      setSubtitleDelay(Duration(milliseconds: ms));
      return delta;
    }
    return null;
  }

  /// Discard a pending sync capture (Clear/cancel).
  void clearSubSync() {
    subSyncVoiceMs = null;
    subSyncTextMs = null;
  }

  /// Grab the current video frame and save it to the gallery (Pictures on
  /// Windows). Returns true on
  /// success. NOTE: subtitles are a Flutter overlay, so they are NOT part of the
  /// captured frame — only the raw video.
  Future<bool> captureScreenshot() async {
    try {
      final bytes = await player.screenshot(format: 'image/png');
      if (bytes == null || bytes.isEmpty) {
        _toast("Couldn't capture the frame");
        return false;
      }
      final name = 'Zangetsu_${DateTime.now().millisecondsSinceEpoch}';
      // Kept as before: if access is denied, request it and retry once.
      try {
        await Gal.putImageBytes(bytes, name: name);
      } on GalException {
        await Gal.requestAccess();
        await Gal.putImageBytes(bytes, name: name);
      }
      // Windows has no gallery; the image lands in Pictures.
      _toast('Saved to Pictures');
      return true;
    } catch (_) {
      _toast('Screenshot failed');
      return false;
    }
  }

  /// Read a single mpv property as a string, for the in-player info overlay.
  /// Read-only — never touches playback. Returns null when unavailable.
  Future<String?> mpvStat(String property) async {
    final p = player.platform;
    if (p is! NativePlayer) return null;
    try {
      final v = await p.getProperty(property);
      return v.isEmpty ? null : v;
    } catch (_) {
      return null;
    }
  }

  Future<void> setSubtitleDelay(Duration d) async {
    subtitleDelay = d;
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty('sub-delay', (d.inMilliseconds / 1000).toString());
      } catch (_) {}
    }
  }

  Future<void> setAudioDelay(Duration d) async {
    audioDelay = d;
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty(
          'audio-delay',
          (d.inMilliseconds / 1000).toString(),
        );
      } catch (_) {}
    }
  }

  /// Re-apply the current sync offsets (mpv resets them on a new file).
  Future<void> _reapplySync() async {
    if (subtitleDelay != Duration.zero) await setSubtitleDelay(subtitleDelay);
    if (audioDelay != Duration.zero) await setAudioDelay(audioDelay);
  }

  /// Apply the saved subtitle styling (size / font / colour / background /
  /// position) via mpv. Called after each open and whenever the user changes a
  /// style preference.
  Future<void> applySubtitleStyle() async {
    final p = player.platform;
    if (p is! NativePlayer) return;
    final prefs = sl<PlaybackPrefs>();
    // Text colour: prefer the new hex pref (#RRGGBBAA → mpv #AARRGGBB), else
    // fall back to the legacy white/yellow token.
    final color =
        _mpvColor(prefs.subtitleColorHex) ??
        (prefs.subtitleColor == 'yellow' ? '#FFFFFF00' : '#FFFFFFFF');
    // Box behind subtitles: prefer the new opacity slider (0–1 → alpha over
    // black), else the legacy on/off toggle. mpv colour is #AARRGGBB.
    final bgOpacity = prefs.subtitleBgOpacity;
    final back = bgOpacity > 0
        ? '#${_alphaHex(bgOpacity)}000000'
        : (prefs.subtitleBackground ? '#A0000000' : '#00000000');
    // Each property is set independently so a single rejected value can't abort
    // the rest (the old single try/catch did).
    Future<void> set(String k, String v) async {
      try {
        await p.setProperty(k, v);
      } catch (_) {}
    }

    // ASS/SSA subtitles carry their OWN embedded styling. With libass ON
    // (styled subtitles) keep it faithful — 'no' preserves signs/karaoke/
    // positions, which is the whole point; the style sheet then governs only
    // plain srt/vtt. With libass OFF this value is inert (a Flutter overlay
    // renders text), but 'force' stays the sensible default there.
    await set(
      'sub-ass-override',
      sl<PlaybackPrefs>().styledSubtitles ? 'no' : 'force',
    );
    await set('sub-scale', prefs.subtitleScale.toString());
    // Empty clears a previously selected font when Reset restores defaults.
    // Skipping the property would leave the old libass family active forever.
    // Windows: always written, so Reset clears an old font. Phone and TV
    // keep setting it only when one is chosen.
    if (Platform.isWindows || prefs.subtitleFont.isNotEmpty) {
      await set('sub-font', prefs.subtitleFont);
    }
    await set('sub-color', color);
    await set('sub-back-color', back);
    // Outline preset → libass. This used to be a hardcoded border size, so
    // every preset (glow, bold, drop shadow…) drew the same thin black edge
    // and only the Flutter overlay ever honoured the choice — the preview
    // promised a look libass never delivered.
    //
    // libass has no "glow": a glow IS a coloured border with the blur turned
    // up, which is what `sub-blur` does. The numbers mirror
    // [buildSubtitleShadows] so both renderers land in the same place.
    final o = libassOutline(
      prefs.subtitleOutlineType,
      prefs.subtitleOutlineWidth,
    );
    final outlineColor =
        _mpvColor(prefs.subtitleOutlineColorHex) ?? '#FF000000';
    await set('sub-border-color', outlineColor);
    await set('sub-border-size', o.border.toStringAsFixed(1));
    await set('sub-blur', o.blur.toStringAsFixed(1));
    await set('sub-shadow-offset', o.shadow.toStringAsFixed(1));
    // Shadows follow the outline colour, so a drop shadow reads as the user's
    // choice rather than a second, always-black effect.
    await set('sub-shadow-color', outlineColor);
    await set('sub-pos', prefs.subtitlePosition.toString());
    // media_kit renders text subtitles via a Flutter overlay (not libass), so
    // the above mpv props are ignored in practice — the real styling is the
    // Video's SubtitleViewConfiguration. Bump so the player screen rebuilds it.
    subtitleStyleRev.value++;
  }

  /// Convert a `#RRGGBBAA` (or `#RRGGBB`) hex string into mpv's alpha-first
  /// `#AARRGGBB` form. Returns null on a malformed/empty value so the caller
  /// can fall back to the legacy token.
  static String? _mpvColor(String hex) {
    final h = hex.replaceFirst('#', '').trim();
    if (h.length == 6) return '#FF${h.toUpperCase()}';
    if (h.length == 8) {
      final rgb = h.substring(0, 6);
      final a = h.substring(6, 8);
      return '#${a.toUpperCase()}${rgb.toUpperCase()}';
    }
    return null;
  }

  /// Two-digit hex (00–FF) for an opacity in 0–1, for mpv's alpha-first colour.
  static String _alphaHex(double opacity) {
    final v = (opacity.clamp(0.0, 1.0) * 255).round();
    return v.toRadixString(16).padLeft(2, '0').toUpperCase();
  }

  /// Set the in-app volume (0–200%) via mpv's own 'volume' property — this is
  /// independent of the Android system volume — and persist it as the default.
  Future<void> setVolumeBoost(int percent) async {
    final v = percent.clamp(0, 200);
    await sl<PlaybackPrefs>().setVolumeBoost(v);
    // Windows: the boost multiplies the user's 0-100 level, so changing it
    // keeps that level instead of jumping to the boost value.
    if (_desktopVolume) {
      await _applyUserVolume();
      return;
    }
    // Real software gain via mpv's native volume property (0–200, softvol).
    final p = player.platform;
    if (p is NativePlayer) {
      try {
        await p.setProperty('volume', v.toString());
      } catch (_) {}
    }
  }

  // ── Windows volume (player-6) ─────────────────────────────────────────────
  // Keys, wheel and slider work on a familiar 0-100 "user" level. The saved
  // volume boost (100-200%) is applied on top: mpv volume = user * boost / 100
  // (volume-max is 200), so a volume change never resets the boost.

  /// Hive key (desktop_prefs box) holding the last non-zero user level.
  static const desktopVolumeKey = 'player_volume';

  /// True where the user/boost split applies (Windows UI only).
  bool get _desktopVolume => defaultTargetPlatform == TargetPlatform.windows;

  // Current 0-100 level; starts at the level saved last session.
  late double _userVolume = _savedUserVolume();

  // Level to come back to when unmuting.
  double _volumeBeforeMute = 100;

  /// The 0-100 level saved last session, or 100 when none is saved.
  static double _savedUserVolume() {
    final raw = DesktopPrefs.readRaw(desktopVolumeKey);
    return raw is num ? raw.toDouble().clamp(0.0, 100.0) : 100.0;
  }

  /// The saved volume boost (100-200%), 100 when prefs are not set up.
  int get _boostPercent => sl.isRegistered<PlaybackPrefs>()
      ? sl<PlaybackPrefs>().volumeBoost.clamp(100, 200)
      : 100;

  /// mpv's `volume` for a 0-100 [user] level with the boost applied.
  double _mpvVolumeFor(double user) =>
      (user.clamp(0.0, 100.0) * _boostPercent / 100).clamp(0.0, 200.0);

  /// The 0-100 user level shown by the slider for mpv's [mpvVolume].
  double userVolumeFromMpv(double mpvVolume) =>
      (mpvVolume * 100 / _boostPercent).clamp(0.0, 100.0);

  /// The current 0-100 user level.
  double get userVolume => _userVolume;

  /// Whether the user level is muted (0).
  bool get userMuted => _userVolume <= 0;

  /// Sets the 0-100 user level; the boost stays applied on top. Non-zero
  /// levels are saved so the next session starts at them.
  Future<void> setUserVolume(double level) async {
    _userVolume = level.clamp(0.0, 100.0);
    if (_userVolume > 0) {
      // Also the level M unmutes back to, even after dragging to 0.
      _volumeBeforeMute = _userVolume;
      unawaited(DesktopPrefs.writeRaw(desktopVolumeKey, _userVolume));
    }
    await _applyUserVolume();
  }

  /// One Up / Down / wheel step; returns the new 0-100 level.
  double stepUserVolume(double delta) {
    final next = (_userVolume + delta).clamp(0.0, 100.0);
    unawaited(setUserVolume(next));
    return next;
  }

  /// M: mutes, or unmutes back to the level from before. Returns the new
  /// 0-100 level.
  double toggleUserMute() {
    final double next;
    if (_userVolume > 0) {
      _volumeBeforeMute = _userVolume;
      next = 0;
    } else {
      next = _volumeBeforeMute > 0 ? _volumeBeforeMute : 100;
    }
    unawaited(setUserVolume(next));
    return next;
  }

  /// Sends the user level, with the boost on top, to mpv.
  Future<void> _applyUserVolume() async {
    try {
      await player.setVolume(_mpvVolumeFor(_userVolume));
    } catch (_) {}
  }

  /// The mpv audio-filter chain from prefs. Volume boost is NOT here — it's the
  /// native `volume` property (see _configureMpv). Only dynaudnorm lives in the
  /// af chain (opt-in normalization).
  /// Windows: always empty, its libmpv has no dynaudnorm (see
  /// [mpvAudioFilterChain]).
  String _audioFilterChain() {
    return mpvAudioFilterChain(
      normalize: sl<PlaybackPrefs>().audioNormalize,
      isWindows: Platform.isWindows,
    );
  }

  /// Whether this player can apply audio normalization. False on Windows,
  /// whose libmpv has no dynaudnorm filter, so the setting is hidden there.
  static bool get audioNormalizationSupported => !Platform.isWindows;

  Future<void> _applyAudioFilters() async {
    final p = player.platform;
    if (p is! NativePlayer) return;
    try {
      await p.setProperty('af', _audioFilterChain());
    } catch (_) {}
  }

  /// Toggle dynamic audio normalization (mpv 'dynaudnorm' filter) and persist.
  /// Windows: does nothing (see [audioNormalizationSupported]).
  Future<void> toggleAudioNormalize() async {
    if (!audioNormalizationSupported) return;
    final prefs = sl<PlaybackPrefs>();
    await prefs.setAudioNormalize(!prefs.audioNormalize);
    await _applyAudioFilters();
  }

  Future<void> _persist({bool flush = false}) async {
    if (peek) return; // just looking — leave saved progress alone
    // Windows: a link that has not shown a picture or sound yet never saves
    // (its clock can run on subtitles alone over a dead video host).
    if (!shouldSaveDesktopResume(
      isWindows: Platform.isWindows,
      awaitingDecode: _desktopAwaitingDecode,
    )) {
      return;
    }
    // Nothing watched yet — don't overwrite a real mark with position 0.
    if (_lastPos <= Duration.zero) return;
    // Ignore a clearly bogus position (mpv occasionally emits a spurious huge
    // value mid-seek) — saving it corrupts the resume mark and can make a title
    // un-resumable (it then tries to seek past the end forever).
    if (_lastDur > Duration.zero &&
        _lastPos > _lastDur + const Duration(seconds: 5)) {
      return;
    }
    // While we're still trying to seek back to a resume point, don't let the low
    // positions we play through in the meantime clobber the saved mark.
    if (_pendingResume > Duration.zero &&
        _lastPos + const Duration(seconds: 3) < _pendingResume) {
      return;
    }
    // Glitch guard: during playback the position can't legitimately advance much
    // faster than wall-clock. A big forward jump that ISN'T a user seek is a
    // garbage value (broken-metadata remote MP4s emit these) — saving it would
    // corrupt the mark and stall every future resume. Reject it.
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_goodPosMs > 0 && nowMs - _userSeekMs > 3000) {
      final elapsed = Duration(milliseconds: nowMs - _goodPosMs);
      final jump = _lastPos - _goodPos;
      if (jump > elapsed * 4 + const Duration(seconds: 10))
        return; // implausible
    }
    _goodPos = _lastPos;
    _goodPosMs = nowMs;
    // Save resume even when the duration is unknown (downloaded HLS files):
    // ResumeMark.finished is false at duration 0, so resume still seeks back.
    await resume.save(
      sourceId,
      _showKey,
      currentEpisode.id,
      _lastPos,
      _lastDur,
    );
    final h = history;
    final title = showTitle;
    if (h != null && title != null) {
      await h.save(
        HistoryEntry(
          sourceId: sourceId,
          showId: showUrl ?? sourceId,
          showTitle: title,
          cover: cover,
          coverHeaders: coverHeaders,
          thumbnail: currentEpisode.thumbnail,
          showUrl: showUrl ?? '',
          category: _activeCategory,
          episodeId: currentEpisode.id,
          episodeNumber: currentEpisode.number,
          episodeUrl: currentEpisode.url,
          position: _lastPos,
          duration: _lastDur,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
          malId: malId,
        ),
        flush: flush,
      );
    }
    _maybeScrobble();
  }

  void _syncSimkl({bool? buffering, bool completed = false}) {
    if (peek ||
        isClosed ||
        _simklOpening ||
        state.loadingSources ||
        state.active == null ||
        !_startedThisSource ||
        !sl.isRegistered<TrackerHub>()) {
      return;
    }
    final ep = currentEpisode;
    final n = ep.number;
    _simklPlayback ??= sl<TrackerHub>().simklPlayback(
      malId: malId,
      tmdbId: tmdbId,
      tmdbIsTv: tmdbIsTv,
      imdbId: imdbId,
      episode: n != null && n.isFinite && n > 0 && n == n.truncateToDouble()
          ? n.toInt()
          : null,
      season: ep.season,
      seasonEpisode: seasonEpisodeOf(episodes, ep),
    );
    _simklPlayback?.update(
      positionMs: _lastPos.inMilliseconds,
      durationMs: _lastDur.inMilliseconds,
      playing: _playing && !(buffering ?? player.state.buffering),
      completed: completed,
    );
  }

  /// Mark the anime CURRENT when playback starts.
  void _markWatching() {
    if (peek) return;
    // Windows: rewatching a Completed show keeps it Completed, so do not tell
    // the trackers it is "watching" again.
    if (defaultTargetPlatform == TargetPlatform.windows &&
        ListAutoStatus.instance.currentStatus(showUrl) == WatchStatus.completed) {
      return;
    }
    if (malId == null &&
        (scrobbleTitle == null || scrobbleTitle!.isEmpty) &&
        tmdbId == null &&
        (imdbId == null || imdbId!.isEmpty)) {
      return;
    }
    if (!sl.isRegistered<TrackerHub>()) return;
    sl<TrackerHub>().markWatching(
      malId: malId,
      title: scrobbleTitle,
      tmdbId: tmdbId,
      tmdbIsTv: tmdbIsTv,
      imdbId: imdbId,
    );
  }

  /// Windows: show URLs already reported as started this session, and the
  /// episode indices already reported as finished.
  bool _listStartReported = false;
  final Set<int> _listFinishReported = {};

  /// Windows list automation (see [ListAutoStatus]): "started" once real
  /// watching begins (2 min in, or 15% of a short episode), "finished" at the
  /// same 92% mark the tracker scrobble uses. Previews never count.
  void _maybeReportListStatus({bool force = false}) {
    if (peek || defaultTargetPlatform != TargetPlatform.windows) return;
    final url = showUrl;
    if (url == null || url.isEmpty) return;
    final pos = _lastPos.inMilliseconds;
    final dur = _lastDur.inMilliseconds;
    if (!_listStartReported &&
        (force || pos >= 120000 || (dur > 0 && pos >= dur * 0.15))) {
      _listStartReported = true;
      unawaited(ListAutoStatus.instance.onStarted(url));
    }
    final finished = force || (dur > 0 && pos >= dur * 0.92);
    if (finished && _listFinishReported.add(state.currentIndex)) {
      unawaited(ListAutoStatus.instance.onFinished(url, currentEpisode.number));
    }
  }

  void _maybeScrobble({bool force = false}) {
    _maybeReportListStatus(force: force);
    if (malId == null &&
        (scrobbleTitle == null || scrobbleTitle!.isEmpty) &&
        tmdbId == null &&
        (imdbId == null || imdbId!.isEmpty)) {
      return; // nothing to identify the title by
    }
    if (!force) {
      if (_lastDur <= Duration.zero) return; // can't gauge % without duration
      if (_lastPos.inMilliseconds < _lastDur.inMilliseconds * 0.92) return;
    }
    final idx = state.currentIndex;
    if (_scrobbled.contains(idx)) return;
    final ep = currentEpisode.number;
    if (ep == null || ep <= 0 || ep != ep.truncateToDouble()) return;
    if (!sl.isRegistered<TrackerHub>()) return;
    _scrobbled.add(idx);
    sl<TrackerHub>().scrobble(
      malId: malId,
      title: scrobbleTitle,
      tmdbId: tmdbId,
      tmdbIsTv: tmdbIsTv,
      imdbId: imdbId,
      episode: ep.toInt(),
      simklLive: _simklPlayback != null && _lastDur > Duration.zero,
      // Deliberately the raw field, not seasonOf(): that falls back to parsing
      // the episode title, and a guessed season written into someone's watch
      // history is worse than the flat numbering it would replace.
      season: currentEpisode.season,
      seasonEpisode: seasonEpisodeOf(episodes, currentEpisode),
    );
  }

  /// Push "Watching {title}" with timestamps Discord interpolates into a
  /// progress bar. Waits for a known duration so Discord doesn't keep a first
  /// payload with no end time (rate-limited).
  void _pushDiscordWatching() {
    final discordTitle = showTitle ?? scrobbleTitle;
    if (discordTitle == null ||
        discordTitle.isEmpty ||
        _lastDur <= Duration.zero ||
        !sl.isRegistered<DiscordRpc>()) {
      return;
    }
    unawaited(
      sl<DiscordRpc>().setWatching(
        title: discordTitle,
        episodeLabel: discordEpisodeLabel(
          currentEpisode,
          fallbackNumber: state.currentIndex + 1,
        ),
        posterUrl: cover,
        position: _lastPos,
        duration: _lastDur,
        playing: !_discordPaused,
        // Friend tapping "Open in Zangetsu" lands on this exact title (or the
        // install page without the app). Same anime/movie call as episode
        // enrichment so the link's type hint matches.
        openUrl: ShareLink.watchUrl(
          sourceId: sourceId,
          url: showUrl,
          title: discordTitle,
          type: (scrobbleTitle != null || malId != null)
              ? ProviderType.anime
              : ProviderType.movie,
          cover: cover,
        ),
      ),
    );
  }

  /// Bumped (Windows only) when episode names arrive in the background, so
  /// the player header can swap "E1" for "E1 · The Name" without waiting for
  /// some other change to rebuild it.
  final ValueNotifier<int> episodeTitlesRev = ValueNotifier<int>(0);

  Future<void> _enrichEpisodeTitles() async {
    if (!sl.isRegistered<EpisodeMetadataService>()) return;
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    try {
      // The list being enriched. Kept so a list swapped in meanwhile (Sub/Dub
      // switch) is not overwritten with names meant for the old one.
      final base = episodes;
      var mal = malId;
      // Windows: a player opened without a MAL id (Continue Watching, Home,
      // an id-less source) never had a way to look the names up, which is
      // why the header usually showed only "E1". Find the id from the show's
      // name the same way the detail page does, but only when some episode
      // really has no name yet. Runs in the background; playback never
      // waits for it.
      if (windows &&
          mal == null &&
          tmdbId == null &&
          episodesMissingNames(base)) {
        mal = await _lookupMalIdForNames();
        if (isClosed) return;
      }
      final next = await sl<EpisodeMetadataService>().enrich(
        episodes: base,
        type: (scrobbleTitle != null || mal != null)
            ? ProviderType.anime
            : ProviderType.movie,
        malId: mal,
        tmdbId: tmdbId,
        tmdbIsTv: tmdbIsTv,
      );
      if (isClosed || identical(next, episodes)) return;
      if (windows && !identical(base, episodes)) return;
      episodes = next;
      // Windows: tell the header the names are here.
      if (windows) episodeTitlesRev.value++;
    } catch (_) {
      /* keep source titles */
    }
  }

  /// Windows: the MAL id for this anime, found from its title on AniList.
  /// Null when it is not an anime, has no title, or nothing matched in time.
  Future<int?> _lookupMalIdForNames() async {
    final title = (scrobbleTitle ?? '').trim();
    if (title.isEmpty || !sl.isRegistered<MetadataEnrichment>()) return null;
    try {
      return await sl<MetadataEnrichment>()
          .resolveMalId(
            MediaDetail(
              id: showUrl ?? title,
              title: title,
              url: showUrl ?? '',
              type: ProviderType.anime,
              sourceId: sourceId,
            ),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      return null;
    }
  }

  /// Client-mode: apply the host's state without re-broadcasting. Seeks only on
  /// meaningful drift (the controller already gates with needsCorrection).
  Future<void> applyRemote({
    required bool playing,
    required Duration position,
    double? rate,
  }) async {
    if ((_lastPos - position).abs() > const Duration(milliseconds: 2500)) {
      // Reuse the robust resume machinery so the seek lands on flaky hosts.
      _pendingResume = position;
      await player.seek(position);
    }
    if (rate != null && rate > 0) player.setRate(rate);
    if (playing && !player.state.playing) player.play();
    if (!playing && player.state.playing) player.pause();
  }

  /// Saves the resume mark and history now and waits until both are written.
  /// close() starts the same save without waiting for it; the Windows
  /// floating player waits on this first, so a profile switch right after
  /// closing it cannot land the last history entry in the new profile.
  Future<void> flushProgress() => _persist(flush: true).catchError((_) {});

  @override
  Future<void> close() {
    _simklPlayback?.stop();
    // Leaving supersedes anything still in flight. Every delayed continuation
    // in here bails when _gen moves on, so bumping it once is what stops one
    // firing into a disposed player: the resume watchdog sleeps 15s, then 4s
    // more, then seeks — and a tester who left before that landed on
    // `Assertion failed: "[Player] has been disposed"`. Its only other guard
    // was "a newer open replaced me", which closing never was.
    //
    // Before _persist, which doesn't consult _gen — the resume mark is still
    // written on the way out.
    _gen++;
    _stopDesktopLatePoll(); // Windows R5: no late-mirror reads after closing
    // Stop waiting for the connection: nothing should reopen a closed player.
    final waiting = _onlineListener;
    if (waiting != null) {
      BootConnectivity.instance.offline.removeListener(waiting);
      _onlineListener = null;
    }
    AppLogger.instance.log(
      '[player-lifecycle] cubit close start gen=$_gen '
      'active=${state.active?.label ?? state.active?.url ?? 'none'}',
    );
    // SILENCE FIRST, then detach the player. Exit must not wait for storage,
    // network, torrent cleanup, or a provider callback; those finish after the
    // route is gone. Native player teardown is coordinated separately below so
    // it cannot race an in-flight player.open().
    unawaited(player.pause().catchError((_) {}));
    unawaited(_persist(flush: true).catchError((_) {}));
    // Leaving the player → drop Watching. Do not immediately restore a
    // "Playing" browse status; that is what kept the profile occupied after
    // the episode ended. Detail screens set browsing on their own init.
    if (sl.isRegistered<DiscordRpc>()) {
      sl<DiscordRpc>().clear(delay: DiscordRpc.playerExitClearDelay);
    }
    // Windows: take this player out of the media overlay / taskbar buttons.
    _detachDesktopMedia();
    for (final s in _subs) {
      s.cancel();
    }
    // Leaving drops the progressive subscription with it: late sweep events
    // have no listener, so nothing merges into a closed player. (The sweep
    // itself still ends via abortSweeps from the player screen's dispose.)
    unawaited(_cancelProgressive().catchError((_) {}));
    _startTimer?.cancel();
    _neverStartedTimer?.cancel();
    _desktopSilentTimer?.cancel();
    _desktopTorrentStartTimer?.cancel();
    _toastTimer?.cancel();
    _discordPauseTimer?.cancel();
    // Stop any active torrent stream + delete its buffered pieces.
    unawaited(_stopTorrent().catchError((_) {}));
    toast.dispose();
    subtitleStyleRev.dispose();
    shaderFallbackRev.dispose();
    episodeTitlesRev.dispose();
    fillerEpisodes.dispose();
    // Stop first, wait for any in-flight open to settle, then dispose. The
    // route has already gone; this runs independently without allowing a late
    // open callback to recreate the old native video surface.
    _nativeTeardown ??= _lifecycle
        .close(
          stop: () async {
            AppLogger.instance.log('[player-lifecycle] native stop start');
            try {
              await player.stop();
              AppLogger.instance.log('[player-lifecycle] native stop done');
            } catch (error) {
              AppLogger.instance.log(
                '[player-lifecycle] native stop error $error',
              );
            }
          },
          dispose: () async {
            AppLogger.instance.log('[player-lifecycle] native dispose start');
            try {
              DesktopHangWatch.step('player dispose');
              await player.dispose();
              AppLogger.instance.log('[player-lifecycle] native dispose done');
            } catch (error) {
              AppLogger.instance.log(
                '[player-lifecycle] native dispose error $error',
              );
            }
          },
        )
        .catchError((_) {});
    unawaited(_nativeTeardown!);
    return super.close();
  }
}
