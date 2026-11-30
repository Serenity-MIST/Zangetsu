import 'dart:async';
import 'dart:io';
import '../../core/desktop/desktop_focus_repair.dart';
import '../../core/desktop/desktop_context_menu.dart';
import '../../core/desktop/desktop_player_input.dart';
import '../../core/desktop/desktop_shortcuts.dart';
import '../../core/desktop/desktop_window.dart';
import '../../core/desktop/desktop_reveal.dart';
import '../detail/desktop_single_download_dialog.dart';
import '../detail/download_source_lookup.dart';
import 'package:path/path.dart' as pathlib;
import 'package:path_provider_windows/path_provider_windows.dart';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:media_kit/media_kit.dart' show Track;
import 'package:flutter/gestures.dart' show kPrimaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:floating/floating.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/cache/app_image_cache.dart';
import '../../core/ui/copy_playback_link.dart';
import '../../core/di/injector.dart';
import '../../core/metadata/title_logo_service.dart';
import '../../core/playback/tv_playback_helpers.dart' show mediaItemForPlayback;
import '../../core/theme/theme_controller.dart';
import '../../core/playback/filler_service.dart';
import '../../core/repository/catalogue_repository.dart';
import '../../core/repository/source_repository.dart';
import '../../core/zmode/playback_resolver.dart';
import '../../core/zmode/zmode_ids.dart';
import '../../core/tracker/tracker_hub.dart';
import '../../core/playback/external_player.dart';
import '../../core/logging/app_logger.dart';
import 'phone_playback_launch.dart';
import 'desktop_buffering_gate.dart';
import 'desktop_floating_player.dart';
import 'desktop_pip_controls.dart';
// Windows: keeps the Skip / Skip recap pill still under the mouse.
import 'desktop_skip_pill.dart';
import 'desktop_watch_page.dart' show desktopPlayerTip;
import 'episode_player_route.dart';
import 'in_app_mini_player.dart';
import 'player_engine_fallback.dart';
import 'player_error_view.dart';
import '../../core/download/download_manager.dart';
import '../../core/download/download_record.dart';
import '../downloads/episode_download_icon.dart';
import '../downloads/episode_download_source_sheet.dart';
import '../../core/playback/playback_prefs.dart';
import 'subtitle_style.dart';
import 'subtitle_font_service.dart';
import 'player_lifecycle.dart';
import '../../core/torrent/torrent_util.dart';
import '../downloads/downloaded_episode_playback.dart';
import '../../core/models/episode.dart';
import '../../core/models/film.dart';
import '../../core/models/episode_title.dart';
import '../../core/models/video_source.dart';
import '../../core/playback/resume_store.dart';
import '../../core/playback/tv_track_helpers.dart' show tvEpisodeUrl;
import '../../core/ui/episode_player_sheet.dart' show showMirrorSheet;
import '../../core/stremio/stremio_manager.dart';
import '../../core/stremio/stremio_ref.dart';
import '../../core/stremio/stremio_stream_mapping.dart';
import '../detail/stremio_episode_links_sheet.dart';
import '../../core/ui/app_toast.dart';
import '../../core/playback/parental_guide_service.dart';
import '../../core/playback/skip_service.dart';
import '../../core/playback/source_selection.dart';
import '../../core/playback/subtitle_language.dart';
import '../../core/playback/subtitle_search_service.dart';
import '../../core/playback/watch_history.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/app_dialog.dart';
import '../../core/ui/desktop_docked_panel.dart' show DesktopPanelColors;
import '../../core/ui/episode_unavailable_dialog.dart';
import '../../core/ui/badge.dart';
import '../../core/ui/brand_loader.dart';
import 'playback_loading_title.dart';
import '../../core/ui/frosted_surface.dart';
import '../../core/ui/subtitle_language_picker.dart';
import '../detail/cubit/detail_cubit.dart' show seasonOf, seasonsOf;
import '../detail/detail_screen.dart' show DetailScreen;
import '../../core/models/media_item.dart';
import '../../core/models/provider_info.dart' show ProviderType;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import '../../core/cast/cast_controller.dart';
import '../../core/cast/cast_proxy.dart';
import '../watch_together/watch_together_controller.dart';
import '../watch_together/ui/room_panel.dart';
import '../../core/app_mode.dart';
import '../../core/tv/tv_focusable.dart';
import '../settings/settings_screen.dart';
import 'player_controller.dart';
import 'desktop_ambient_frame.dart';
import 'desktop_player_hud.dart';
import 'desktop_video_click.dart';
import 'player_watch_page.dart';
import 'watch_page_motion.dart';
import 'watch_page_info.dart';
import 'player_controls_config.dart';
import 'player_tv_controls.dart';
import 'parental_guide_card.dart';
import 'seek_preview.dart';
import 'color_profiles.dart';
import 'shader_presets.dart';
import 'drm_player_screen.dart';
import '../../l10n/l10n.dart';

part 'player_cast_panel.dart';
part 'player_overlays.dart';
part 'player_controls_overlay.dart';
part 'player_seek_bar.dart';
part 'player_controls_widgets.dart';
part 'player_episodes_panel.dart';
part 'player_sheets.dart';

/// Fullscreen player: a live [Video] with a tap-to-toggle
/// overlay (auto-hiding), configurable double-tap seek, long-press 2x speed, a
/// stream-bound seek slider, and Speed / Audio / Quality / Source / Next
/// controls. Forces landscape + immersive UI while open and restores portrait
/// on dispose.
/// External players that forward HTTP request headers (Referer/Origin/Cookie)
/// to the stream. Players NOT on this list (VLC, SPlayer, LeePlayer, …) ignore
/// them, so a header-gated source 403s — for those, `_launchExternalThenPop`
/// hands the player the local header-injecting proxy URL instead (which adds
/// the headers upstream). Prefix-matched to cover package variants (e.g. MX
/// Player free `.ad` + `.pro`).
const List<String> kHeaderForwardingPlayers = [
  'com.mxtech.videoplayer', // MX Player (free .ad + pro)
  'com.brouken.player', // Just Player
];

/// True when [headers] carry a gating header (Referer/Origin/Cookie) that the
/// chosen external player [pkg] cannot forward — so the stream would 403 and we
/// should use the built-in player instead. Pure so it is unit-testable.
@visibleForTesting
bool headerGatedButPlayerCant(Map<String, String>? headers, String pkg) {
  if (headers == null || headers.isEmpty || pkg.isEmpty) return false;
  final gated = headers.keys.any((k) {
    final lk = k.toLowerCase();
    return lk == 'referer' || lk == 'origin' || lk == 'cookie';
  });
  if (!gated) return false;
  return !kHeaderForwardingPlayers.any(pkg.startsWith);
}

/// Physical turns switch between the portrait page and landscape fullscreen.
/// Returns null when nothing should change.
@visibleForTesting
PlayerPresentation? rotationPresentation({
  required Orientation? last,
  required Orientation current,
  required PlayerPresentation presentation,
}) {
  if (last == null || last == current) {
    return null;
  }
  if (current == Orientation.landscape &&
      presentation == PlayerPresentation.watchPage) {
    return PlayerPresentation.fullscreen;
  }
  if (current == Orientation.portrait &&
      presentation == PlayerPresentation.fullscreen) {
    return PlayerPresentation.watchPage;
  }
  return null;
}

@visibleForTesting
PlayerPresentation initialPresentation({
  required bool isTv,
  required String orientation,
  required bool isLandscape,
  bool windows = false,
}) {
  // Windows: playback always starts on the watch page; theatre mode and full
  // screen are reached from there (and Back from them returns to it).
  if (windows && !isTv) return PlayerPresentation.watchPage;
  if (isTv ||
      (orientation != 'portrait' && (orientation != 'system' || isLandscape))) {
    return PlayerPresentation.fullscreen;
  }
  return PlayerPresentation.watchPage;
}

/// Windows: the layout to show when the window goes in or out of full screen,
/// and what to remember. Going full screen always shows the theatre layout
/// ([PlayerPresentation.fullscreen]) and remembers where it came from (the
/// first record wins); leaving full screen goes back to that layout and
/// forgets it. With nothing remembered (full screen was already on when the
/// player opened) the layout stays as it is.
@visibleForTesting
({PlayerPresentation presentation, PlayerPresentation? before})
desktopFullScreenLayout({
  required bool fullScreen,
  required PlayerPresentation current,
  PlayerPresentation? before,
}) {
  if (fullScreen) {
    return (
      presentation: PlayerPresentation.fullscreen,
      before: before ?? current,
    );
  }
  return (presentation: before ?? current, before: null);
}

/// True when [url] is already served by a local proxy (localhost / 127.0.0.1) —
/// e.g. a CloudStream extractor's own proxy.
///
/// No longer gates the external-player hand-off. It used to: such URLs were
/// passed through untouched because they were assumed to be header-injected
/// already. They aren't — an extractor's proxy forwards whatever UA called it,
/// so VLC's UA reached Cloudflare and drew a 403. They now go through our proxy
/// like any other header-gated source.
@visibleForTesting
bool isLocalStreamUrl(String url) {
  final u = url.toLowerCase();
  return u.startsWith('http://localhost') ||
      u.startsWith('http://127.0.0.1') ||
      u.startsWith('https://localhost') ||
      u.startsWith('https://127.0.0.1');
}

/// True when [url] is an MPEG-DASH manifest (`.mpd`, ignoring any query string).
/// External players can't reliably play header-gated DASH and our proxy only
/// rewrites HLS, so these route to the built-in player.
@visibleForTesting
bool isDashUrl(String url) =>
    url.toLowerCase().split('?').first.endsWith('.mpd');

/// The speed a hold-to-speed gesture goes back to when the finger lifts:
/// whatever was playing when the hold began.
///
/// It used to be a hard-coded 1.0, so holding for a second threw away a speed
/// the viewer had chosen by hand — pick 2x, hold, let go, and you were at 1x
/// with nothing saying why.
///
/// [current] is guarded because mpv reports a rate of 0 in the moment a track
/// is still opening. Restoring that would leave the video stopped with no
/// obvious way back, so anything not positive falls back to normal speed.
double rateToRestoreAfterHold(double current) => current > 0 ? current : 1.0;

/// How Flutter samples the video texture when it stretches it to the screen.
/// Windows uses the bicubic filter (sharper when a 720p or 480p episode is
/// shown bigger than its own size); phone keeps media_kit's default.
///
/// A video above 1440p (a 4K film) on Windows goes back to media_kit's plain
/// bilinear filter: its texture is already at least screen sized and only
/// ever shrunk, where bicubic adds nothing visible but costs a weak iGPU a
/// lot on every frame. [videoWidth]/[videoHeight] are mpv's video size, null
/// while it is not known yet (then the normal Windows filter is used).
@visibleForTesting
FilterQuality videoFilterQuality({
  required bool windows,
  int? videoWidth,
  int? videoHeight,
}) {
  if (!windows) return FilterQuality.low;
  if (videoWidth != null &&
      videoHeight != null &&
      isAbove1440p(videoWidth, videoHeight)) {
    return FilterQuality.low;
  }
  return FilterQuality.high;
}

/// Windows: the theater watch page shown while the player is still being set
/// up (see `_desktopWatchPageLoadingShell` in [PlayerScreen]). The small
/// player shows the dimmed cover with its loading spinner; the title,
/// details and the episode list (when already known) sit where the real
/// page puts them. Every button except Back does nothing yet.
@visibleForTesting
PlayerWatchPage desktopWatchLoadingPage({
  required List<Episode> episodes,
  required int startIndex,
  required String? showTitle,
  required String? showDescription,
  required String? cover,
  required Map<String, String>? coverHeaders,
  required bool isMovie,
  required bool autoplay,
  required VoidCallback onBack,
}) {
  final idx = episodes.isEmpty ? 0 : startIndex.clamp(0, episodes.length - 1);
  final episode = episodes.isEmpty
      ? const Episode(id: '', title: '', url: '')
      : episodes[idx];
  final art = (cover ?? '').trim();
  final thumb = (episode.thumbnail ?? '').trim();
  void none() {}
  return PlayerWatchPage(
    key: const ValueKey('watch-loading-shell'),
    // The cover, dimmed, where the video will be.
    video: Stack(
      fit: StackFit.expand,
      children: [
        if (art.isNotEmpty)
          CachedNetworkImage(
            imageUrl: art,
            httpHeaders: coverHeaders,
            fit: BoxFit.cover,
            memCacheWidth: 1080,
            errorWidget: (c, u, e) => const ColoredBox(color: Colors.black),
            placeholder: (c, u) => const ColoredBox(color: Colors.black),
          ),
        const ColoredBox(color: Color(0x99000000)),
      ],
    ),
    header: resolveWatchPageHeader(
      episode: episode,
      showTitle: showTitle,
      showDescription: showDescription,
      isMovie: isMovie,
    ),
    isMovie: isMovie,
    showTitle: showTitle,
    coverHeaders: coverHeaders,
    coverUrl: thumb.isNotEmpty ? thumb : cover,
    // The small player shows the loading state.
    loading: true,
    firstFrameStream: const Stream<int?>.empty(),
    positionStream: const Stream<Duration>.empty(),
    durationStream: const Stream<Duration?>.empty(),
    playingStream: const Stream<bool>.empty(),
    initialPlaying: false,
    initialPosition: Duration.zero,
    initialDuration: Duration.zero,
    hasPrevious: false,
    autoplay: autoplay,
    episodes: watchPageEpisodes(
      episodes: episodes,
      currentIndex: idx,
      isMovie: isMovie,
      showTitle: showTitle,
      coverFallback: cover,
    ),
    onTogglePlay: none,
    onSeek: (_) {},
    onPrevious: none,
    onNext: none,
    onFullscreen: none,
    onBack: onBack,
    onServer: none,
    onAudio: none,
    onSubtitles: none,
    onMore: none,
    onOpenEpisode: (_) {},
    onComments: none,
    onAutoplayChanged: (_) {},
  );
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.sourceId,
    required this.resume,
    required this.resolveSources,
    this.resolveDownloadedSources,
    this.localOnly = false,
    this.pollSources,
    this.episodes = const [],
    this.startIndex = 0,
    this.episodesResolver,
    this.resumeEpisodeId,
    this.resumeEpisodeNumber,
    this.resumePosition = Duration.zero,
    this.history,
    this.showTitle,
    this.showDescription,
    this.cover,
    this.coverHeaders,
    this.loadingLogo,
    this.loadingBackdrop,
    this.showUrl,
    this.downloadShowId,
    this.category,
    this.malId,
    this.scrobbleTitle,
    this.tmdbId,
    this.tmdbIsTv = false,
    this.imdbId,
    this.peek = false,
    this.availableCategories = const [],
    this.joinRoomCode,
    this.playerOverride,
    this.initialSource,
    this.engineFallback,
    this.onEngineChange,
    this.engineRecovery = false,
    bool? isMovie,
    this.adopt,
  }) : _isMovie = isMovie;

  /// Windows: a playback coming back from the floating mini player. The
  /// page takes that live session over (same player, same position) instead
  /// of resolving and opening the episode again. Null everywhere else.
  final FloatingPlayback? adopt;

  /// Windows: this page again, set up to take [playback] over from the
  /// floating mini player (expand). A room join is not repeated.
  PlayerScreen adopting(FloatingPlayback playback) => PlayerScreen(
    sourceId: sourceId,
    resume: resume,
    resolveSources: resolveSources,
    resolveDownloadedSources: resolveDownloadedSources,
    localOnly: localOnly,
    pollSources: pollSources,
    episodes: episodes,
    startIndex: startIndex,
    episodesResolver: episodesResolver,
    resumeEpisodeId: resumeEpisodeId,
    resumeEpisodeNumber: resumeEpisodeNumber,
    resumePosition: resumePosition,
    history: history,
    showTitle: showTitle,
    showDescription: showDescription,
    cover: cover,
    coverHeaders: coverHeaders,
    loadingLogo: loadingLogo,
    loadingBackdrop: loadingBackdrop,
    showUrl: showUrl,
    downloadShowId: downloadShowId,
    category: category,
    malId: malId,
    scrobbleTitle: scrobbleTitle,
    tmdbId: tmdbId,
    tmdbIsTv: tmdbIsTv,
    imdbId: imdbId,
    peek: peek,
    availableCategories: availableCategories,
    playerOverride: playerOverride,
    initialSource: initialSource,
    engineFallback: engineFallback,
    onEngineChange: onEngineChange,
    engineRecovery: engineRecovery,
    isMovie: _isMovie,
    adopt: playback,
  );

  /// A mirror picked from the episode list's long-press menu, opened instead
  /// of the adaptive default. One-shot: the cubit clears it after the first
  /// episode so nothing later is affected.
  final VideoSource? initialSource;
  final PlayerEngineFallback? engineFallback;
  final void Function(PlaybackEngine, PhonePlaybackFailure, Future<void>)?
  onEngineChange;
  final bool engineRecovery;

  /// Uses movie wording without changing the playable entries.
  final bool? _isMovie;
  bool get isMovie =>
      _isMovie ??
      isFilmContent(
        episodes: episodes,
        showTitle: showTitle,
        tmdbId: tmdbId,
        tmdbIsTv: tmdbIsTv,
        zmUrl: showUrl,
      );

  /// Set by the episode list's long-press sheet: play this one episode here,
  /// ignoring the Settings default. Empty string means the built-in player
  /// even when an external one is configured. Null keeps today's behaviour of
  /// reading [PlaybackPrefs.externalPlayerPackage].
  final String? playerOverride;

  final String? downloadShowId;
  final String sourceId;
  final ResumeStore resume;
  final Future<List<VideoSource>> Function(String episodeUrl) resolveSources;

  /// Resolves a finished local download for an episode, if one exists.
  /// Checked before Z-mode's progressive online resolver.
  final Future<List<VideoSource>?> Function(String episodeUrl)?
  resolveDownloadedSources;

  /// A Downloads-screen session must never substitute an online stream if its
  /// local file disappears between the tile check and player startup.
  final bool localOnly;

  /// Optional reader for links that finish resolving AFTER [resolveSources]
  /// returned. That call comes back on the first usable link so playback starts
  /// quickly, while the rest keep resolving natively instead of being cancelled;
  /// this is how the Sources sheet ends up complete without anything having
  /// waited. Null keeps the previous behaviour exactly.
  final Future<({List<VideoSource> sources, bool done})> Function(
    String episodeUrl,
  )?
  pollSources;

  /// Either pass [episodes] directly, or an [episodesResolver] that the player
  /// awaits behind its branded loader (so navigation is instant — no blocking
  /// spinner before pushing). [resumeEpisodeId] picks the start index once
  /// resolved.
  final List<Episode> episodes;
  final int startIndex;
  final Future<List<Episode>> Function()? episodesResolver;
  final String? resumeEpisodeId;

  /// Episode number of the entry being resumed, used to re-find the episode
  /// when [resumeEpisodeId] no longer matches (a provider regenerated the
  /// opaque episode id between sessions).
  final double? resumeEpisodeNumber;

  /// Position the Continue Watching entry recorded — a reliable fallback when
  /// the per-episode ResumeStore key no longer matches. Zero (the default) for
  /// fresh plays, which fall back to the normal ResumeStore lookup.
  final Duration resumePosition;

  // Optional show-context threaded into history (Continue Watching feed).
  final WatchHistory? history;
  final String? showTitle;
  final String? showDescription;
  final String? cover;
  final Map<String, String>? coverHeaders;
  final String? loadingLogo;
  final String? loadingBackdrop;
  final String? showUrl;
  final String? category;

  /// MyAnimeList id (anime) for AniList auto-scrobble. Null = no scrobbling.
  final int? malId;

  /// Anime title used to resolve the AniList entry when [malId] is absent.
  /// Non-null only for anime.
  final String? scrobbleTitle;

  /// TMDB id (movies/series) for Simkl tracking; [tmdbIsTv] selects namespace.
  final int? tmdbId;
  final bool tmdbIsTv;

  /// Opened just to look, not as the current place — nothing is persisted.
  /// Passed straight through to the cubit, which owns every write.
  final bool peek;

  /// IMDb id (movies/series) for Simkl tracking when no TMDB id is exposed.
  final String? imdbId;

  /// Sub/Dub categories this title offers. When length <= 1 the player hides
  /// the Version (Sub/Dub) section. Switching re-resolves the current episode
  /// in the chosen language (see [PlayerCubit.switchCategory]).
  final List<String> availableCategories;

  /// When non-null the player auto-joins this Watch Together room code after
  /// the session is wired. Used by the Join-from-anywhere flow in the sheet.
  final String? joinRoomCode;

  @override
  // Recovery keeps a stable host while replacing only the player session.
  // ignore: no_logic_in_create_state
  State<PlayerScreen> createState() {
    final preferred = stremioPlayerPackage(
      sourceId,
      initialSource,
      // P4: effective value = '' on Windows, so a phone backup's player id
      // never redirects the Windows player; the phone reads the stored value.
      playerOverride ?? sl<PlaybackPrefs>().effectiveExternalPlayerPackage,
    );
    // Not gated on autoPlayerFallback: a torrent must yield native→mpv even
    // with the toggle off (see tryOtherPlayer), and only this host actually
    // performs the swap via onEngineChange. Without it that handoff silently
    // no-ops — the native player closes and nothing replaces it.
    if (engineFallback == null &&
        Platform.isAndroid &&
        !sl<AppMode>().isTv &&
        (preferred.isEmpty || preferred == PlaybackPrefs.androidPlayerId)) {
      return _PlayerEngineHostState();
    }
    return _PlayerScreenState();
  }
}

// Keep the route alive so returning to Detail still refreshes watched progress.
class _PlayerEngineHostState extends State<PlayerScreen> {
  final _fallback = PlayerEngineFallback();
  PhonePlaybackFailure? _failure;
  PlaybackEngine? _engine;
  int _generation = 0;
  bool _changing = false;

  @override
  Widget build(BuildContext context) {
    // Opaque, not blank: the native Activity already finished by the time
    // this shows, so an empty widget lets Detail flash through underneath
    // for a frame. A full-bleed loader reads as "switching player", not
    // "closed".
    if (_changing) {
      return ColoredBox(
        color: Colors.black,
        child: Center(
          child: SizedBox(
            width: 36,
            height: 36,
            child: CircularProgressIndicator(
              color: AppColors.accent,
              strokeWidth: 2.5,
            ),
          ),
        ),
      );
    }
    final failure = _failure;
    return PlayerScreen(
      key: ValueKey(_generation),
      sourceId: widget.sourceId,
      resume: widget.resume,
      resolveSources: widget.resolveSources,
      resolveDownloadedSources: widget.resolveDownloadedSources,
      localOnly: widget.localOnly,
      pollSources: widget.pollSources,
      episodes: failure?.episodes ?? widget.episodes,
      startIndex: failure?.index ?? widget.startIndex,
      episodesResolver: failure == null ? widget.episodesResolver : null,
      resumeEpisodeId: failure == null ? widget.resumeEpisodeId : null,
      resumeEpisodeNumber: failure == null ? widget.resumeEpisodeNumber : null,
      resumePosition: failure?.position ?? widget.resumePosition,
      history: widget.history,
      showTitle: widget.showTitle,
      showDescription: widget.showDescription,
      cover: widget.cover,
      coverHeaders: widget.coverHeaders,
      loadingLogo: widget.loadingLogo,
      loadingBackdrop: widget.loadingBackdrop,
      showUrl: widget.showUrl,
      downloadShowId: widget.downloadShowId,
      category: failure?.category ?? widget.category,
      malId: widget.malId,
      scrobbleTitle: widget.scrobbleTitle,
      tmdbId: widget.tmdbId,
      tmdbIsTv: widget.tmdbIsTv,
      imdbId: widget.imdbId,
      peek: widget.peek,
      availableCategories: widget.availableCategories,
      joinRoomCode: widget.joinRoomCode,
      playerOverride: _engine == null
          ? widget.playerOverride
          : _engine == PlaybackEngine.mpv
          ? ''
          : PlaybackPrefs.androidPlayerId,
      initialSource: failure == null
          ? widget.initialSource
          : _fallback
                .blockedUrls(
                  failure.episodes[failure.index].url,
                  failure.category,
                )
                .contains(failure.source.url)
          ? null
          : failure.source,
      engineFallback: _fallback,
      engineRecovery: failure != null,
      onEngineChange: (engine, request, teardown) async {
        if (!mounted || _changing) return;
        setState(() => _changing = true);
        // Wait only for this session, not another paused player underneath it.
        await teardown;
        if (!mounted) return;
        setState(() {
          _engine = engine;
          _failure = request;
          _generation++;
          _changing = false;
        });
      },
      isMovie: widget.isMovie,
    );
  }
}

class _PlayerScreenState extends State<PlayerScreen> {
  /// Which player this screen should hand off to: the episode list's one-off
  /// pick when there is one, otherwise the standing Settings default.
  ///
  /// Resolved in a single place because three separate branches consult it —
  /// the initState hand-off, the header-gated proxy path, and the launch call.
  /// Reading prefs directly in each is how an override gets honoured by two of
  /// them and silently dropped by the third.
  String get _chosenPlayer => stremioPlayerPackage(
    widget.sourceId,
    widget.initialSource,
    // P4: Windows ignores a stored phone player (see the getter's notes).
    widget.playerOverride ?? sl<PlaybackPrefs>().effectiveExternalPlayerPackage,
  );

  late final PlayerEngineFallback _engineFallback =
      widget.engineFallback ?? PlayerEngineFallback();
  bool _switchingEngine = false;
  Completer<void>? _engineTeardown;
  PhonePlaybackFailure? _nativeEngineFailure;

  bool get _canTryOtherPlayer =>
      widget.onEngineChange != null &&
      Platform.isAndroid &&
      !sl<AppMode>().isTv &&
      sl<PlaybackPrefs>().autoPlayerFallback &&
      (_chosenPlayer.isEmpty || _chosenPlayer == PlaybackPrefs.androidPlayerId);

  late final PlayerCubit _c;
  final WatchTogetherController _room = sl<WatchTogetherController>();

  // Stored so we can remove it in dispose() — the singleton outlives this screen.
  late final VoidCallback _roomListener;
  bool _attached = false; // true only after _wireRoom() runs

  // Position sampled down to whole seconds. The always-mounted Skip / Next-episode
  // pills only care about second-granularity, but the raw position stream fires
  // ~once per decoded frame — so a StreamBuilder on it rebuilt (and forced a
  // Flutter frame) every ~1/60s the whole time the video played, pinning the
  // panel at 60 even for 24fps video. Sampling to seconds lets Flutter fall back
  // to redrawing only when the video texture actually updates. Broadcast (mpv's
  // position stream is), so both pills can share this one subscription.
  late final Stream<Duration> _positionBySecond = _c.player.stream.position
      .map((p) => Duration(seconds: p.inSeconds))
      .distinct();

  bool _controlsVisible = true;
  bool _holding = false; // long-press 2x active

  /// The speed to go back to when a hold ends. Captured at the start of the
  /// hold, because the release used to pass a literal 1.0 — so holding for a
  /// second silently threw away a speed the viewer had picked by hand.
  double _rateBeforeHold = 1.0;
  Timer? _hideTimer;

  // Double-tap seek indicator (accumulates on rapid taps, shows a running total).
  Timer? _seekLabelTimer;
  int _seekAccum = 0; // accumulated seconds in the current burst
  int _seekSide = 0; // -1 = left/rewind, +1 = right/forward, 0 = hidden
  int _seekTick = 0; // bumps each tap → re-keys the indicator so it replays
  // The real seek is debounced: rapid taps bump the indicator instantly but the
  // player only jumps once, after tapping stops — one smooth jump instead of a
  // buffer-stutter per tap. Signed pending seconds, not yet applied.
  Timer? _seekDebounceTimer;
  int _pendingSeek = 0;

  // Tap-zone burst tracking. The side zones used to hand double-tap-seek to
  // GestureDetector.onDoubleTapDown, but that recognizer holds the gesture
  // arena for kDoubleTapTimeout (300ms) on every FIRST tap — so a plain tap on
  // the left/right third sat there for 300ms before the controls showed or hid,
  // while the centre third (tap-only) and the locked screen resolved on lift.
  // A tap that looks ignored gets retried, and the retry landed inside that
  // window and became a seek, so the controls never toggled at all. Spotting
  // the double tap here instead keeps the arena free — see [_tapZone] for how
  // hide and show are split so a seek never flashes the bars.
  static const Duration _tapBurstWindow = Duration(milliseconds: 280);
  DateTime? _lastZoneTapAt;
  int _lastZoneTapSide = 0; // -1 = left, 0 = centre, +1 = right
  int _zoneTapCount = 0; // taps so far in the current burst
  Timer? _showTimer; // queued reveal, dropped if the tap turns into a seek

  // ── Pinch-to-zoom (continuous, CloudStream-style: 1×–4×, pan + snap-back) ──
  // Driven by a passive Listener watching raw pointers (NOT a scale recognizer),
  // so the existing 1-finger brightness/volume/scrub gestures stay untouched —
  // a 2-finger pinch just sets _pinching, which those handlers bail on.
  double _zoom = 1.0; // current video zoom (1.0 = fit-to-screen)
  Offset _zoomPan = Offset.zero; // pan offset while zoomed in
  int _zoomIndex = -1; // episode this zoom belongs to (reset on episode change)
  bool _pinching = false; // 2 fingers down → suppress the 1-finger swipes
  double? _fullscreenExitStartY;
  final _fullscreenRotationPull = ValueNotifier(0.0);
  final Map<int, Offset> _pointers = {}; // live pointers tracked for the pinch
  double _pinchBaseDist = 0; // finger spread when the pinch started
  double _pinchBaseZoom = 1.0;
  Offset _pinchBaseFocal = Offset.zero;
  Offset _pinchBasePan = Offset.zero;

  // Duration tracked off the stream so the slider has a max even before
  // a position event arrives.
  Duration _duration = Duration.zero;

  // User's preferred double-tap seek step (±5/10/15/30s), read once at session
  // start. Backed by PlaybackPrefs.doubleTapSeconds.
  //
  // Windows reads these prefs live instead, so a change made in Settings
  // during playback applies on return; phone and TV read them once at open.
  final int _seekSecondsAtOpen = sl<PlaybackPrefs>().doubleTapSeconds;

  /// Current seek step (live on Windows, read once elsewhere).
  int get _seekSeconds => _windowsDesktopUi
      ? sl<PlaybackPrefs>().doubleTapSeconds
      : _seekSecondsAtOpen;

  // ── Brightness / volume swipe gestures ──────────────────────────────────
  final bool _gesturesAtOpen = sl<PlaybackPrefs>().gestureControls;

  /// Touch volume/brightness gestures apply only outside the Windows player.
  bool get _gesturesEnabled => !Platform.isWindows && _gesturesAtOpen;
  // Horizontal drag-to-seek. Its own switch, not part of [_gesturesEnabled],
  // which only ever meant the vertical brightness/volume swipes.
  final bool _swipeSeekAtOpen = sl<PlaybackPrefs>().swipeSeek;

  /// Touch swipe seeking; Windows uses the mouse and keyboard instead.
  bool get _swipeSeekEnabled => !Platform.isWindows && _swipeSeekAtOpen;
  final bool _holdSpeedAtOpen = sl<PlaybackPrefs>().holdSpeed;

  /// Hold-to-speed, touch player only.
  bool get _holdSpeedEnabled => !Platform.isWindows && _holdSpeedAtOpen;
  final bool _skipIntroAtOpen = sl<PlaybackPrefs>().skipIntro;

  /// The intro-skip setting (live on Windows, read once elsewhere).
  bool get _skipIntroEnabled =>
      _windowsDesktopUi ? sl<PlaybackPrefs>().skipIntro : _skipIntroAtOpen;
  // Fields for the in-player info overlay (read once; live on Windows). Shown
  // on demand via the ⓘ button in the top bar, NOT auto with the controls.
  final List<String> _infoFieldsAtOpen = sl<PlaybackPrefs>().playerInfoFields;

  /// Field selection for the on-demand information overlay.
  List<String> get _infoFields => _windowsDesktopUi
      ? sl<PlaybackPrefs>().playerInfoFields
      : _infoFieldsAtOpen;
  bool _infoPanelOpen = false;
  bool _flashing = false; // brief white flash on screenshot capture
  // Always-on plain-text quality label (top-right), independent of the ⓘ panel.
  final bool _alwaysShowQualityAtOpen = sl<PlaybackPrefs>().alwaysShowQuality;

  /// The quality label setting (live on Windows, read once elsewhere).
  bool get _alwaysShowQuality => _windowsDesktopUi
      ? sl<PlaybackPrefs>().alwaysShowQuality
      : _alwaysShowQualityAtOpen;
  // MegaSkip — manual jump-forward button (Aniyomi-style). Read once at open
  // (the player is recreated per session, like the other prefs above); live
  // on Windows.
  final bool _megaSkipAtOpen = sl<PlaybackPrefs>().megaSkip;
  final int _megaSkipSecondsAtOpen = sl<PlaybackPrefs>().megaSkipSeconds;

  /// Whether MegaSkip shows (live on Windows, read once elsewhere).
  bool get _megaSkipEnabled =>
      _windowsDesktopUi ? sl<PlaybackPrefs>().megaSkip : _megaSkipAtOpen;

  /// MegaSkip jump distance (live on Windows, read once elsewhere).
  int get _megaSkipSeconds => _windowsDesktopUi
      ? sl<PlaybackPrefs>().megaSkipSeconds
      : _megaSkipSecondsAtOpen;
  bool _megaFlash = false; // brief "+Ns" flash shown right after a MegaSkip tap
  Timer? _megaFlashTimer;
  bool _dragIsBrightness = false; // left half = brightness, right half = volume
  double _dragValue = 0; // running 0..1 value during a vertical drag
  int _lastHudPct = -1; // last HUD %, to haptic-tick when crossing a landmark
  // HUD shown while adjusting (Netflix-style brightness/volume indicator).
  bool _hudVisible = false;
  double _hudValue = 0;
  bool _hudIsBrightness = false;
  Timer? _hudTimer;

  /// Windows: volume / seek feedback on the theater watch page (the full
  /// player reuses [_AdjustHud] and [_SeekIndicator] above for the same).
  final DesktopHudController _watchHud = DesktopHudController();

  /// Windows: the 0-100 user volume (boost applied on top by the cubit),
  /// for the theater page's volume button. Built once per session.
  late final Stream<double> _userVolumeStream = _c.player.stream.volume.map(
    _c.userVolumeFromMpv,
  );

  // ── Lock / zoom / drag-seek / up-next ─────────────────────────────────────
  bool _locked = false; // controls + gestures disabled
  // Aspect cycle: Fit (contain) → Fill (cover) → Stretch (fill).
  static const List<(BoxFit, String)> _fits = [
    (BoxFit.contain, 'Fit'),
    (BoxFit.cover, 'Fill'),
    (BoxFit.fill, 'Stretch'),
  ];
  int _fitIndex = 0;
  // Horizontal drag-to-seek.
  bool _hSeeking = false;
  Duration _hSeekStart = Duration.zero;
  Duration _hSeekTarget = Duration.zero;
  // "Up next" auto-advance card.
  Timer? _upNextTimer;
  int _upNextLeft = 0;
  bool _upNext = false;

  // Sleep timer.
  Timer? _sleepTimer;
  bool _sleepActive = false; // a timer or end-of-episode stop is armed
  bool _sleepEndOfEpisode = false;
  bool _sleepCloseApp = false; // when it fires, exit the app (not just pause)

  bool _chatOpen = false; // in-room chat panel visible

  // ── Chromecast ────────────────────────────────────────────────────────────
  CastState _prevCastState = CastState.unavailable;
  // Soft-sub the user picked for the receiver. Null = no captions on the TV.
  Subtitle? _castSubtitle;

  // TV bar visibility — only used when [AppMode.isTv] is true.
  // Stored here so [PopScope] can gate it at the Scaffold level.
  bool _tvBarVisible = true;

  bool _ready = false; // the player session (cubit) is built
  PlayerRouteTeardownLease? _routeTeardownLease;
  // Set when a Watch Together join can't resolve the room's source on this
  // device — show a clear message instead of silently bouncing to a portrait
  // home screen.
  String? _loadError;

  // Android uses its activity window. iOS uses the mpv video texture.
  // `floating` powers the manual button + the status poll; auto-PiP-on-leave is
  // done natively (MainActivity) because the plugin's OnLeavePiP only works on
  // Android 12+ and silently no-ops on older devices.
  final Floating _floating = Floating();
  static const MethodChannel _pipChannel = MethodChannel('zangetsu/pip');
  static const _iosPipChannel = MethodChannel('zangetsu/ios_pip');
  bool _pipSupported = false; // device supports PiP + we're on Android
  bool _inPip = false; // currently rendering inside the PiP window
  StreamSubscription<PiPStatus>? _pipSub;
  StreamSubscription<bool>? _iosPipPlaying;
  // Playing / video-size listeners that keep the PiP window's buttons and
  // aspect ratio current. PiP-only — they don't feed anything else.
  final List<StreamSubscription<dynamic>> _pipStateSubs = [];

  /// Set while the dead-end dialog is up, so a stream of error states can't
  /// stack a second copy of it.
  bool _handlingDeadEnd = false;

  Future<void> _handleDeadEnd(String message) async {
    if (_handlingDeadEnd || !mounted) return;
    _handlingDeadEnd = true;
    AppLogger.instance.log(
      '[player-route] dead-end dialog open loading=${_c.state.loadingSources} '
      'error=${message.split('\n').first}',
    );
    final again = await showPlaybackDeadEnd(context, message);
    if (!mounted) return;
    _handlingDeadEnd = false;
    AppLogger.instance.log(
      '[player-route] dead-end dialog closed retry=$again',
    );
    if (again) {
      _c.openEpisode(_c.state.currentIndex);
      return;
    }
    // maybePop, not pop: the player is not always the top route (a sheet may
    // still be closing), and popping the wrong one would take the whole screen
    // out from under them.
    await Navigator.of(context).maybePop();
  }

  /// Windows: whether the window was already fullscreen when the player
  /// opened. Leaving the player puts the window back that way, so going
  /// fullscreen for an episode never leaves the app stuck in fullscreen.
  /// Null until the native answer arrives.
  bool? _windowFullscreenOnOpen;

  /// Windows: the playback this page takes over from the floating mini
  /// player (expand), or null for a normal open.
  FloatingPlayback? get _adopted => _windowsDesktopUi ? widget.adopt : null;

  /// Windows: set once this page gave its playback to the floating mini
  /// player. dispose() then leaves the player, its progress saving, the
  /// room hook-up and the trailer lease running for the card.
  bool _handedOff = false;

  @override
  void initState() {
    super.initState();
    final adopted = _adopted;
    if (adopted != null) {
      // Read now, before going back to full screen below: leaving this page
      // later should put the window back the way it is at this moment.
      _windowFullscreenOnOpen = DesktopWindow.fullscreen.value;
      if (adopted.fullScreen && !DesktopWindow.fullscreen.value) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          unawaited(
            DesktopWindow.setFullscreen(true).catchError((Object _) {}),
          );
        });
      }
    } else if (Platform.isWindows) {
      unawaited(
        DesktopWindow.isFullscreen()
            .then((v) => _windowFullscreenOnOpen = v)
            .catchError((Object _) => _windowFullscreenOnOpen = false),
      );
    }
    // Windows: follow the mini player / always-on-top state (the runner can
    // also change it, e.g. Esc in the mini window).
    if (_windowsDesktopUi) {
      DesktopWindow.miniPlayer.addListener(_onDesktopWindowModeChanged);
      DesktopWindow.alwaysOnTop.addListener(_onDesktopWindowModeChanged);
      // Full screen from anywhere (F, F11, the buttons, double-click, the
      // runner) switches the layout; leaving it goes back (see
      // [_onDesktopFullScreenChanged]).
      DesktopWindow.fullscreen.addListener(_onDesktopFullScreenChanged);
      // The window may already be full screen when the player opens: no
      // change fires then, so show the theatre layout once after the first
      // frame (leaving full screen then returns to the watch page).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (DesktopWindow.fullscreen.value) _showFullScreenLayoutOnOpen();
      });
      unawaited(
        DesktopWindow.isFullscreen()
            .then((full) {
              if (full) _showFullScreenLayoutOnOpen();
            })
            .catchError((Object _) {}),
      );
    }
    // Refresh the "enhancement shaders downloaded?" flag so the in-player picker
    // gates correctly (they're fetched on demand from Settings). Fire-and-forget.
    unawaited(ShaderPresets.refreshDownloaded());
    // Routed through resolvePhonePlayerRoute (unit-tested): the external
    // branch matches any non-empty id, so the native choice must never fall
    // through into it — that pops straight back to Detail.
    switch (resolvePhonePlayerRoute(
      isAndroid: Platform.isAndroid,
      chosenPlayer: _chosenPlayer,
      initialSource: widget.initialSource,
    )) {
      case PhonePlayerRoute.exo:
        _launchExoThenPop();
        return;
      case PhonePlayerRoute.external:
        _launchExternalThenPop();
        return;
      case PhonePlayerRoute.inApp:
        break;
    }
    if (dockedPlayer.value == null) {
      _initInApp();
    } else {
      unawaited(_initAfterClosingDock());
    }
    if (Platform.isAndroid && !sl<AppMode>().isTv && _followSensor) {
      _orientationTurns = const EventChannel('zangetsu/player_orientation')
          .receiveBroadcastStream()
          .listen(
            (turn) {
              if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
              _followSensor = true;
              // The observer only reports a settled posture (dead zone between),
              // so hold it until the next turn; opening all four sides lets the
              // system flip on a small tilt. 2 = Configuration.ORIENTATION_LANDSCAPE.
              SystemChrome.setPreferredOrientations(
                turn == 2
                    ? const [
                        DeviceOrientation.landscapeLeft,
                        DeviceOrientation.landscapeRight,
                      ]
                    : const [DeviceOrientation.portraitUp],
              );
            },
            onError: (Object error) {
              AppLogger.instance.log(
                '[player] Orientation sensor unavailable: $error',
              );
            },
          );
    }
  }

  /// Watching upright (the ⟳ button). Starts from the saved Default
  /// orientation — landscape unless the user picked otherwise.
  bool _portraitMode = sl<PlaybackPrefs>().playerOrientation == 'portrait';

  /// The saved orientation selects the opening layout; Auto follows rotation.
  PlayerPresentation _presentation = PlayerPresentation.fullscreen;

  /// Season filter for the watch-page episode list. Null = all seasons; a
  /// new episode resets it so the list always opens on what is playing.
  int? _watchSeason;

  bool get _watchPageEnabled =>
      !sl<AppMode>().isTv && (!Platform.isAndroid || _chosenPlayer.isEmpty);

  /// Live frames for the watch-page ambient glow. Sampled slowly from the
  /// playing texture (a blurred backdrop needs no frame rate), only while
  /// the page is visible, never in background.
  Timer? _ambientTimer;
  final StreamController<Uint8List?> _ambientFrames =
      StreamController<Uint8List?>.broadcast();

  /// Set once a glow color is up. A paused frame never changes, so there is
  /// nothing new to sample — sampling only runs while the picture moves.
  bool _ambientGlowReady = false;

  /// Permanent give-up kept killing the glow when the player was just slow
  /// to produce its first frame. Now misses only back the sampler off for
  /// a minute instead — slow sources still get their glow eventually.
  int _ambientSkip = 0;
  int _ambientMisses = 0;
  int _ambientEp = -1;

  void _startAmbientSampler() {
    if (!_ready ||
        // Windows has no ambient setting: its watch-page glow always runs.
        (!_windowsDesktopUi && !sl<PlaybackPrefs>().ambientPlayer) ||
        (_ambientTimer?.isActive ?? false)) {
      return;
    }
    _ambientTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      _sampleAmbientFrame();
    });
    _sampleAmbientFrame();
  }

  void _stopAmbientSampler() {
    _ambientTimer?.cancel();
    _ambientTimer = null;
  }

  Future<void> _sampleAmbientFrame() async {
    if (!mounted ||
        !_ready ||
        _presentation != PlayerPresentation.watchPage ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    if (_ambientEp != _c.state.currentIndex) {
      _ambientEp = _c.state.currentIndex;
      _ambientMisses = 0;
      _ambientSkip = 0;
    }
    // Paused with a glow up: the frame is frozen, sampling it again only
    // burns battery for identical bytes.
    if (!_c.player.state.playing && _ambientGlowReady) return;
    if (_ambientSkip > 0) {
      _ambientSkip--;
      return;
    }
    if (_ambientMisses >= 3) {
      // No readable frame three times in a row — back off a minute and
      // try again instead of giving up for the whole episode.
      _ambientMisses = 0;
      _ambientSkip = 10;
      return;
    }
    final sw = Stopwatch()..start();
    try {
      // Windows: a tiny raw frame instead of a full-resolution JPEG (see
      // [_grabSmallAmbientFrame]); phone keeps its JPEG grab.
      final bytes = _windowsDesktopUi
          ? await _grabSmallAmbientFrame()
          : await _c.player.screenshot();
      sw.stop();
      if (!mounted) return;
      if (bytes == null || bytes.isEmpty) {
        _ambientMisses++;
        AppLogger.instance.log(
          '[watch-ambient] frame missed (${_ambientMisses}x) — '
          'hw buffers often unreadable, stills carry the glow',
        );
        return;
      }
      if (sw.elapsedMilliseconds > 800) _ambientSkip = 2;
      // Windows: once a glow colour is up it only needs to drift with the
      // scene, so sample every ~18s (two skipped 6s ticks) instead of 6s.
      if (_windowsDesktopUi && _ambientGlowReady && _ambientSkip < 2) {
        _ambientSkip = 2;
      }
      _ambientMisses = 0;
      _ambientGlowReady = true;
      if (!_ambientFrames.isClosed) _ambientFrames.add(bytes);
    } catch (e) {
      if (!mounted) return;
      _ambientMisses++;
      AppLogger.instance.log('[watch-ambient] frame error: $e');
    }
  }

  /// Windows: a ~32px frame for the ambient glow. mpv hands over the raw
  /// BGRA frame (no JPEG encode of a 1440p/4K picture, which was the
  /// periodic stutter), it is point-sampled down here and wrapped as a tiny
  /// BMP the watch page decodes for free. Falls back to the old JPEG grab
  /// when the raw buffer does not match the reported video size.
  Future<Uint8List?> _grabSmallAmbientFrame() async {
    final raw = await _c.player.safeScreenshot(format: null);
    if (raw == null || raw.isEmpty) return null;
    final small = downscaleBgraToBmp(
      raw,
      _c.player.state.width ?? 0,
      _c.player.state.height ?? 0,
    );
    return small ?? await _c.player.screenshot();
  }

  void _applyPlayerSystemUi() {
    final watchPage =
        _watchPageEnabled && _presentation == PlayerPresentation.watchPage;
    SystemChrome.setEnabledSystemUIMode(
      watchPage ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky,
    );
    if (watchPage) {
      SystemChrome.setSystemUIOverlayStyle(
        const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.light,
          statusBarBrightness: Brightness.dark,
        ),
      );
    }
  }

  void _enterFullscreen({bool fromRotation = false}) {
    _stopAmbientSampler();
    _desktopWatchViaBack = false;
    if (!fromRotation) _followSensor = false;
    _lastOrientation = MediaQuery.orientationOf(context);
    setState(() {
      _duration = _c.player.state.duration;
      _portraitMode = false;
      _presentation = PlayerPresentation.fullscreen;
    });
    _applyPlayerSystemUi();
    // Fullscreen holds the saved orientation, or follows the sensor.
    SystemChrome.setPreferredOrientations(_orientationLock);
  }

  void _enterWatchPage({bool fromRotation = false}) {
    if (!fromRotation) _followSensor = false;
    _startAmbientSampler();
    _lastOrientation = MediaQuery.orientationOf(context);
    setState(() => _presentation = PlayerPresentation.watchPage);
    _portraitMode = true;
    _applyPlayerSystemUi();
    SystemChrome.setPreferredOrientations(_orientationLock);
  }

  /// Physical orientation the last presentation decision was made for. Manual
  /// switches record it so the sensor hook below doesn't flip straight back.
  Orientation? _lastOrientation;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_watchPageEnabled || _docked) return;
    final current = MediaQuery.orientationOf(context);
    if (_lastOrientation == null) {
      _lastOrientation = current;
      // Windows: back from the floating mini player, open in the layout
      // the video was popped out of.
      final initial =
          _adopted?.layout ??
          initialPresentation(
            isTv: false,
            orientation: sl<PlaybackPrefs>().playerOrientation,
            isLandscape: current == Orientation.landscape,
            windows: _windowsDesktopUi,
          );
      _presentation = initial;
      _applyPlayerSystemUi();
      if (initial == PlayerPresentation.watchPage) {
        _startAmbientSampler();
        _portraitMode = true;
        SystemChrome.setPreferredOrientations(_orientationLock);
      } else {
        _applyOrientationWhenCovered();
      }
      return;
    }
    // Windows: a window snapped narrow is not a phone turned upright. Only
    // "Match window shape" ('system', until a manual switch) follows it;
    // "Watch page" / "Full window" keep the layout the user is in.
    if (_windowsDesktopUi && !_followSensor) {
      _lastOrientation = current;
      return;
    }
    final next = rotationPresentation(
      last: _lastOrientation,
      current: current,
      presentation: _presentation,
    );
    _lastOrientation = current;
    if (next == PlayerPresentation.watchPage) {
      _enterWatchPage(fromRotation: true);
    } else if (next == PlayerPresentation.fullscreen) {
      _enterFullscreen(fromRotation: true);
    }
  }

  /// Windows desktop UI (theater watch page, clickable show title). Uses the
  /// target platform, not the host, so tests on a Windows host stay phone.
  bool get _windowsDesktopUi => defaultTargetPlatform == TargetPlatform.windows;

  /// Windows: the one-click show page action (clicking the title in the
  /// player top bar), or null when there is no show to go to (local files,
  /// links without a show URL); null leaves the title inert.
  VoidCallback? get _showPageAction {
    if (!_windowsDesktopUi) return null;
    if (ModalRoute.of(context) is EpisodePlayerRoute) return _openShowPage;
    if (widget.localOnly || (widget.showUrl?.trim().isEmpty ?? true)) {
      return null;
    }
    return _openShowPage;
  }

  /// Windows: straight to the show's detail page in one go. Opened from
  /// Detail (the only caller of [EpisodePlayerRoute]) it simply pops back
  /// there; opened from Home / History / Search it swaps the player for the
  /// show's detail page, so no stray player route is left underneath.
  /// Bypasses the close confirmation on purpose: it is an explicit click.
  /// Fullscreen is restored by [dispose] as on every other exit.
  void _openShowPage() {
    if (!mounted) return;
    final nav = Navigator.of(context);
    if (ModalRoute.of(context) is EpisodePlayerRoute) {
      _leavePlayer();
      return;
    }
    nav.pushReplacement(_showDetailRoute());
  }

  /// The show's detail page, built from the same stub [MediaItem] Home's
  /// Continue Watching cards open. Only call it when [widget.showUrl] is set
  /// (see [_showPageAction]).
  Route<void> _showDetailRoute() {
    final url = widget.showUrl!.trim();
    return DetailScreen.route(
      MediaItem(
        id: widget.downloadShowId ?? url,
        title: widget.showTitle ?? '',
        cover: widget.cover,
        coverHeaders: widget.coverHeaders,
        url: url,
        // Same stub shape Home uses for Continue Watching; Detail reloads
        // the real type from the source.
        type: widget.isMovie ? ProviderType.movie : ProviderType.anime,
        sourceId: widget.sourceId,
        malId: widget.malId,
        tmdbId: widget.tmdbId,
        imdbId: widget.imdbId,
      ),
    );
  }

  /// Windows watch page: the click on the episode title / show line under
  /// the video. Null (title stays plain text) when there is no show to open
  /// (local files, links without a show URL) or for a Watch Together viewer
  /// who is not the host, since that viewer may not pop the video out.
  VoidCallback? get _showWithMiniPlayerAction {
    if (_showPageAction == null) return null;
    if (_attached && _room.room != null && !_room.isHost) return null;
    return _openShowPageWithMiniPlayer;
  }

  /// Windows: opens the show's detail page and, at the same time, sends the
  /// playing video into the floating mini player so it keeps playing in the
  /// corner. Opened from Detail, popping the player already lands there.
  /// When the video cannot pop out (nothing under this page to go back to,
  /// or the player is not ready yet) it falls back to the plain show page.
  void _openShowPageWithMiniPlayer() {
    if (!mounted || _handedOff) return;
    final nav = Navigator.of(context);
    final fromDetail = ModalRoute.of(context) is EpisodePlayerRoute;
    // Built before the pop: this page's widget fields are read here.
    final detail = fromDetail ? null : _showDetailRoute();
    if (!_tryPopOutToFloatingPlayer()) {
      _openShowPage();
      return;
    }
    // The player route is gone now; the detail page goes on top of the
    // page the player was opened from (Home, History, Search...).
    if (detail != null) unawaited(nav.push(detail));
  }

  /// Windows Back from the theater watch page. The Back that brought the
  /// viewer here already counts as the first press of "double back", so it
  /// leaves at once; "confirm" still asks. Phone keeps [_handleCloseRequest].
  ///
  /// Opened straight on the watch page ("Player opens in: Watch page") no
  /// Back has been pressed yet, so "double back" still needs two presses
  /// there; only the full-window → watch-page Back counts as the first one.
  void _handleDesktopWatchBack() {
    final mode = sl<PlaybackPrefs>().closeConfirmation;
    if (mode == 'confirm' || (mode == 'double_back' && !_desktopWatchViaBack)) {
      _handleCloseRequest();
      return;
    }
    _leavePlayer();
  }

  /// Windows: the theater watch page was reached by Back from the full
  /// window (the first press of "double back"). Cleared on going full again.
  bool _desktopWatchViaBack = false;

  /// Back from the full window to the watch page; on Windows it remembers
  /// that this was the first Back (see [_handleDesktopWatchBack]).
  void _backToWatchPage() {
    // Windows full screen: Back first leaves full screen; the layout goes
    // back to where full screen started (see _onDesktopFullScreenChanged).
    if (_windowsDesktopUi && DesktopWindow.fullscreen.value) {
      unawaited(DesktopWindow.exitFullscreen().catchError((Object _) => false));
      return;
    }
    _desktopWatchViaBack = _windowsDesktopUi;
    _enterWatchPage();
  }

  /// Fullscreen Back lands on the watch page instead of leaving the player;
  /// the page's own Back uses the normal close guard.
  ///
  /// Windows Back / Esc / mouse-back, in order: Esc first leaves window
  /// fullscreen ([DesktopPlayerInput]); then the full player drops to the
  /// theater watch page (or opens with it when the default orientation is
  /// portrait); Back there leaves the player ([_handleDesktopWatchBack]).
  /// Clicking the show title in the top bar skips all of that in one click.
  void _handlePlayerBack() {
    if (_watchPageEnabled && _presentation == PlayerPresentation.fullscreen) {
      _backToWatchPage();
      return;
    }
    Navigator.of(context).maybePop();
  }

  /// Follow the device sensor instead of locking, when the saved default is
  /// 'system'. The ⟳ button still locks to one side for the session.
  StreamSubscription<dynamic>? _orientationTurns;
  // Windows never follows the window shape: the layout only changes when the
  // viewer picks theatre mode or full screen.
  bool _followSensor =
      sl<PlaybackPrefs>().playerOrientation == 'system' &&
      defaultTargetPlatform != TargetPlatform.windows;

  /// The orientation this player holds right now. Single source of truth: the
  /// screen pins orientation in more than one place (open, and either side of
  /// the Settings trip), and hardcoding landscape at each of them is what would
  /// throw you back to landscape after a detour.
  List<DeviceOrientation> get _orientationLock => sl<AppMode>().isTv
      ? const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]
      : _followSensor
      ? DeviceOrientation.values
      : PlaybackPrefs.orientationLockFor(
          _portraitMode ? 'portrait' : 'landscape',
        );

  /// Manual layout changes hold that orientation for this session.
  /// The saved orientation preference is unchanged.
  void _toggleOrientation() {
    if (_watchPageEnabled) {
      if (_presentation == PlayerPresentation.fullscreen) {
        _enterWatchPage();
      } else {
        _enterFullscreen();
      }
      _bumpControls();
      return;
    }
    setState(() {
      _followSensor = false;
      _portraitMode = !_portraitMode;
    });
    SystemChrome.setPreferredOrientations(_orientationLock);
    _bumpControls();
  }

  /// Prevents the initial orientation request from being applied twice.
  bool _orientationApplied = false;

  void _applyOrientation() {
    if (_orientationApplied || !mounted || _docked) return;
    _orientationApplied = true;
    SystemChrome.setPreferredOrientations(_orientationLock);
  }

  /// Apply orientation after the opening transition so its snapshot cannot
  /// bleed into the player while Android animates the turn.
  ///
  /// Android takes a snapshot of the window when a rotation is requested and
  /// composites it into the rotation animation. Asking from initState means
  /// that snapshot is the screen we came from, at full opacity, and it gets
  /// drawn mixed into this player for as long as the animation runs. That is
  /// about 17ms on Android 14, too fast to see; on Android 17 it is about
  /// 350ms and reads as two screens at once.
  ///
  /// So wait for this player to be the only thing on screen. It fades in over
  /// `Interval(0.0, 0.75)` of the transition (see
  /// [FadeForwardsPageTransitionsBuilder]), and it is opaque black behind its
  /// video, so past that point nothing underneath contributes to the frame.
  ///
  /// Measured on Android 17, not assumed: at 0.3 the screen behind was still
  /// fully drawn with this player faint on top of it, which is the bug itself.
  /// The outgoing page does not fade here — that only happens through a
  /// delegated transition, which this route does not get.
  void _applyOrientationWhenCovered() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final opening = ModalRoute.of(context)?.animation;
      if (opening == null || opening.status == AnimationStatus.completed) {
        _applyOrientation();
        return;
      }
      void turnOnceCovered() {
        if (opening.value < 0.8) return;
        opening.removeListener(turnOnceCovered);
        _applyOrientation();
      }

      opening.addListener(turnOnceCovered);
      // If that value never arrives — the transition is interrupted, the route
      // is swapped underneath us — the player would sit in portrait for good,
      // which is worse than the thing this avoids.
      Future.delayed(const Duration(milliseconds: 600), _applyOrientation);
    });
  }

  Future<void> _initAfterClosingDock() async {
    // This State may have been created during a build of the navigator.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return;
    await PhoneNativePlayer.closeDockedPlayback();
    final dock = dockedPlayer.value;
    if (dock != null) {
      dock.onClose();
      await WidgetsBinding.instance.endOfFrame;
      await playerRouteTeardownBarrier.waitUntilIdle();
    }
    if (mounted) _initInApp();
  }

  void _initInApp() {
    final adopted = _adopted;
    if (adopted != null) {
      // The floating card's "a player is alive" lease moves to this page.
      _routeTeardownLease ??= adopted.takeLease();
    } else if (_windowsDesktopUi) {
      // Windows: a new playback replaces the floating mini player. Its
      // progress is saved and it is stopped first, so two never play.
      unawaited(DesktopFloatingPlayer.instance.close());
    }
    _routeTeardownLease ??= playerRouteTeardownBarrier.acquire();
    if (!_watchPageEnabled) _applyOrientationWhenCovered();
    _applyPlayerSystemUi();
    // Wake-lock is bound to playback in _startSession, once the player exists.
    // The volume swipe sets the real system volume; hide the OS volume bar so
    // only our own HUD shows (CloudStream draws its own too). Restored on exit.
    if (_gesturesEnabled) {
      FlutterVolumeController.updateShowSystemUI(false);
    }
    _setupPip();
    // Cast state listener — wired here so it is active even before the episode
    // list resolves. The callbacks are guarded on _ready (session built) and on
    // state.active != null, so they are always safe to call.
    _prevCastState = sl<CastController>().state;
    sl<CastController>().removeListener(_onCastStateChanged); // idempotent
    sl<CastController>().addListener(_onCastStateChanged);
    if (adopted != null) {
      // Same session, already playing: no resolve, no re-open.
      _startSession(adopted.cubit.episodes, adopted.cubit.state.currentIndex);
    } else if (widget.episodesResolver != null && widget.episodes.isEmpty) {
      _resolveThenStart(); // instant nav: resolve behind the branded loader
    } else {
      _startSession(widget.episodes, widget.startIndex);
    }
  }

  // Enable the wake-lock while playing/buffering, release it on pause. Only
  // toggles on an actual change so it never spams the platform channel, and
  // respects the keepScreenOn pref (off → never held).
  void _syncWakelock() {
    final want =
        sl<PlaybackPrefs>().keepScreenOn &&
        (_c.player.state.playing || _c.player.state.buffering);
    if (want == _wakelockOn) return;
    _wakelockOn = want;
    if (want) {
      WakelockPlus.enable();
    } else {
      WakelockPlus.disable();
    }
  }

  // ── Chromecast handoff / disconnect-resume ────────────────────────────────

  void _onCastStateChanged() {
    if (!mounted) return;
    final castCtrl = sl<CastController>();
    final newState = castCtrl.state;
    final prev = _prevCastState;
    _prevCastState = newState;

    if (!_ready) return; // session not built yet; nothing to pause/resume

    // --- Handoff: local → cast ---
    if (newState == CastState.connected && prev != CastState.connected) {
      final active = _c.state.active;
      if (active == null) return;
      if (_c.player.state.playing) _c.player.pause(); // pause local mpv first
      _castHandoff(active); // async: start proxy → load onto the receiver
      if (mounted) setState(() {}); // show the "Casting to <TV>" panel
      return;
    }

    // --- Disconnect-resume: cast → local ---
    if (prev == CastState.connected && newState != CastState.connected) {
      sl<CastProxyServer>().stop(); // tear down the LAN proxy
      final resumePos = castCtrl.position;
      if (resumePos > Duration.zero) _c.seekTo(resumePos);
      _c.player.play();
      if (mounted) setState(() {}); // restore the normal player UI
      return;
    }

    // ProgressListener ticks ~1s while playing so resume keeps up.
    if (newState == CastState.connected) {
      _c.syncExternalProgress(castCtrl.position, castCtrl.duration);
    }
  }

  /// Route the current stream through the on-device proxy so the Chromecast
  /// can fetch header-locked HLS (Referer / UA / cookies the Cast receiver
  /// can't send itself), then load it onto the receiver at the current
  /// position. Falls back to the direct URL when no LAN proxy is available —
  /// casting then works only for un-protected streams.
  Future<void> _castHandoff(VideoSource active) async {
    final castCtrl = sl<CastController>();
    final proxy = sl<CastProxyServer>();
    // Prefer the TV's clock once a session is live (source/caption recast).
    final startAt = castCtrl.position > Duration.zero
        ? castCtrl.position
        : _c.currentPosition;
    final duration = castCtrl.duration > Duration.zero
        ? castCtrl.duration
        : _c.player.state.duration;
    // The proxy URL carries no extension, so send the real mime explicitly.
    final mime = castMimeFor(active.container, active.url);

    var url = active.url;
    try {
      final proxied = await proxy.serve(active.url, active.headers);
      if (proxied != null) url = proxied;
    } catch (_) {
      // Proxy failed to start — fall through with the direct URL.
    }
    if (!mounted) return;

    // One VTT track, or none. DMR rejects SRT/ASS/untyped tracks with
    // Invalid Request / 2001; the proxy converts SRT → VTT.
    final chosen = _matchCastSub(active.subtitles);
    _castSubtitle = chosen;
    final tracks = <Subtitle>[];
    if (chosen != null && canCastSubtitle(chosen)) {
      final proxiedSub = proxy.proxify(chosen.url);
      tracks.add(
        Subtitle(
          url: proxiedSub ?? chosen.url,
          lang: chosen.lang,
          label: chosen.label,
          format: 'vtt',
        ),
      );
    }

    castCtrl.loadCurrent(
      url: url,
      container: active.container,
      mime: mime,
      // Headers are injected by the proxy now (the native side ignores them).
      title: widget.showTitle,
      poster: widget.cover,
      subtitles: tracks,
      startAt: startAt,
      duration: duration,
      hlsSegmentFormat: proxy.lastHlsSegmentFormat,
      hlsVideoSegmentFormat: proxy.lastHlsVideoSegmentFormat,
    );
  }

  /// Soft-sub intended for the receiver, rematched after a source change.
  Subtitle? _matchCastSub(List<Subtitle> list) {
    final want = _castSubtitle;
    if (want == null) return null;
    for (final s in list) {
      if (s.url == want.url) return s;
    }
    for (final s in list) {
      if (s.lang == want.lang) return s;
    }
    return want;
  }

  /// Re-send the active stream after the user picks a source or caption.
  Future<void> _maybeRecast() async {
    final castCtrl = sl<CastController>();
    if (castCtrl.state != CastState.connected) return;
    final active = _c.state.active;
    if (active == null) return;
    if (_c.player.state.playing) _c.player.pause();
    await _castHandoff(active);
  }

  // ── Picture-in-Picture ────────────────────────────────────────────────────

  /// Detect PiP support (Android only), then arm auto-PiP on app-leave and
  /// track the PiP status so the UI can collapse to video-only inside the
  /// floating window. Best-effort — any failure just leaves PiP disabled.
  Future<void> _setupPip() async {
    if (Platform.isIOS && !sl<AppMode>().isTv) {
      try {
        final supported = await _iosPipChannel.invokeMethod<bool>('supported');
        if (mounted && supported == true) setState(() => _pipSupported = true);
      } on PlatformException {
        // PiP is optional on this device.
      } on MissingPluginException {
        // This host has no iOS PiP bridge.
      }
      return;
    }
    if (!Platform.isAndroid) return;
    try {
      final available = await _floating.isPipAvailable;
      if (!mounted || !available) return;
      setState(() => _pipSupported = true);
      _pipSub = _floating.pipStatusStream.listen((status) {
        if (!mounted) return;
        final inPip = status == PiPStatus.enabled;
        if (inPip != _inPip) {
          debugPrint(
            '[pip] ${inPip ? 'entered' : 'left'} · '
            'ep=${_c.state.currentIndex} '
            'pos=${_c.player.state.position.inSeconds}s',
          );
          setState(() => _inPip = inPip);
          if (!inPip && _docked) {
            SystemChrome.setPreferredOrientations(const [
              DeviceOrientation.portraitUp,
            ]);
          }
        }
        // Re-push on entry. The stream listeners below only fire on CHANGE,
        // and playback usually starts before this async setup finishes — so
        // the playing stream has already emitted and won't again, leaving the
        // window's icon stuck at whatever the first read happened to catch.
        // This is the one moment the icon is definitely about to be seen.
        if (inPip) _pushPipState();
      });
      // Arm auto-PiP-on-leave natively (works on Android 8.0+, unlike the
      // plugin's OnLeavePiP which needs 12+) — gated by the Playback setting.
      // The manual PiP button is unaffected by this toggle.
      await _pipChannel.invokeMethod('setAutoPip', sl<PlaybackPrefs>().autoPip);

      // The PiP window's own buttons come back up this channel. They call the
      // same controller methods the on-screen transport does — no separate
      // playback path, nothing here changes how the player itself behaves.
      _pipChannel.setMethodCallHandler((call) async {
        if (!mounted) return null;
        switch (call.method) {
          case 'play_pause':
            _c.togglePlay();
          case 'rewind':
            _c.seekBy(const Duration(seconds: -10));
          case 'forward':
            _c.seekBy(const Duration(seconds: 10));
          case 'dismissed':
            if (_ready) await _c.player.pause();
        }
        return null;
      });

      _pushPipState();
      _pipStateSubs.addAll([
        _c.player.stream.playing.listen((_) => _pushPipState()),
        // Fires on the first decoded frame and on every source/quality switch,
        // so the window re-sizes when the video actually changes shape.
        _c.player.stream.height.listen((_) => _pushPipState()),
      ]);
    } catch (_) {
      /* PiP just stays off */
    }
  }

  /// Hand the PiP window the current playback state and video size.
  ///
  /// Android bakes the play/pause icon into the window's action list, so there
  /// is no way to update a single button — the whole set has to be rebuilt and
  /// re-sent. The size rides along on the same call, which is what lets the
  /// window match the real aspect instead of assuming 16:9.
  void _pushPipState() {
    if (!mounted || !_pipSupported || !_ready) return;
    _pipChannel
        .invokeMethod('setState', {
          'playing': _c.player.state.playing,
          'width': _c.player.state.width ?? 0,
          'height': _c.player.state.height ?? 0,
        })
        .catchError((_) => null);
  }

  /// Enter PiP immediately (the player's PiP button).
  Future<void> _enterPip() async {
    if (!_pipSupported) return;
    if (Platform.isIOS) {
      if (!_ready) return;
      final id = _c.videoController.id.value;
      if (id == null) return;
      _iosPipChannel.setMethodCallHandler((call) async {
        if (!mounted) return;
        if (call.method == 'setPlaying' && call.arguments is bool) {
          if (_c.player.state.playing != call.arguments) _c.togglePlay();
        } else if (call.method == 'skip') {
          final seconds = call.arguments;
          if (seconds is num && seconds.isFinite) {
            _c.seekBy(Duration(milliseconds: (seconds * 1000).round()));
          }
        } else if (call.method == 'stopped') {
          await _iosPipPlaying?.cancel();
          _iosPipPlaying = null;
        }
      });
      try {
        final started = await _iosPipChannel.invokeMethod<bool>('start', {
          'textureId': id,
          'playing': _c.player.state.playing,
        });
        if (mounted && started == true) {
          await _iosPipPlaying?.cancel();
          _iosPipPlaying = _c.player.stream.playing.listen((playing) {
            _iosPipChannel
                .invokeMethod<void>('playing', playing)
                .catchError((_) {});
          });
        }
      } on PlatformException {
        // Playback can continue in the watch page.
      }
      return;
    }
    try {
      await _floating.enable(
        const ImmediatePiP(aspectRatio: Rational.landscape()),
      );
    } catch (_) {}
  }

  bool _docked = false;

  /// Set while the page reopens from the mini player so it can animate out
  /// of the dock; cleared after that first frame.
  bool _restoredFromDock = false;

  /// Back asks the watch page to minimize with its own morph.
  final _minimizeRequests = ValueNotifier<int>(0);

  bool get _supportsMinimize =>
      (Platform.isAndroid || Platform.isIOS) &&
      !sl<AppMode>().isTv &&
      sl<PlaybackPrefs>().inAppMiniPlayer &&
      ModalRoute.of(context) is EpisodePlayerRoute;

  VoidCallback? get _minimizeAction =>
      _supportsMinimize && _ready && !_inPip && _c.state.active != null
      ? _minimize
      : null;

  /// [morphed]: the watch page already carried the video to the dock's spot,
  /// so the mini player appears there as-is instead of fading in.
  void _minimize({bool morphed = false}) {
    final route = ModalRoute.of(context);
    if (route is! EpisodePlayerRoute ||
        !route.isCurrent ||
        !_ready ||
        _c.state.active == null ||
        _inPip) {
      return;
    }
    final labels = context.l10n;
    route.dock((video, restore) {
      setState(() => _docked = true);
      _stopAmbientSampler();
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      return InAppMiniPlayer(
        video: video,
        entranceReady: morphed
            ? null
            : _c.videoController.waitUntilFirstFrameRendered,
        playing: _c.player.state.playing,
        playingChanges: _c.player.stream.playing,
        systemPipChanges: Platform.isAndroid && _pipSupported
            ? _floating.pipStatusStream.map(
                (status) => status == PiPStatus.enabled,
              )
            : null,
        playPauseLabel: _c.player.state.playing ? labels.pause : labels.play,
        playLabel: labels.play,
        pauseLabel: labels.pause,
        closeLabel: labels.close,
        restoreLabel: labels.openingLayoutFullscreen,
        onTogglePlayback: _c.togglePlay,
        onClose: _leavePlayer,
        onRestore: () {
          _lastOrientation = MediaQuery.orientationOf(context);
          setState(() {
            _docked = false;
            _restoredFromDock = true;
          });
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _restoredFromDock = false,
          );
          _orientationApplied = false;
          if (_presentation == PlayerPresentation.fullscreen) {
            _applyOrientationWhenCovered();
          } else {
            _startAmbientSampler();
          }
          _applyPlayerSystemUi();
          restore();
        },
      );
    });
  }

  /// Open the native ExoPlayer activity, then leave this screen. Source errors
  /// stay in that player so the user can retry or go back.
  ///
  /// Uses the very player the TV build ships ([launchTvPlayback] →
  /// TvPlayerActivity): a separate Activity with its own SurfaceView, so there
  /// is no media_kit, no libmpv and no Flutter platform view involved. It
  /// carries resume, history, the episode list, the server picker and
  /// subtitles, so switching to it gives up far less than embedding a view
  /// here would.
  ///
  /// Runs INSTEAD of [_initInApp], never after it: that builds a [PlayerCubit]
  /// whose constructor makes a media_kit `Player`, which is exactly what throws
  /// on a device where libmpv never loaded.
  ///
  /// A launch failure is reported here; playback failures are handled by the
  /// native player's retry screen.
  Future<void> _launchExoThenPop() async {
    try {
      var eps = widget.episodes;
      if (eps.isEmpty && widget.episodesResolver != null) {
        eps = await widget.episodesResolver!();
      }
      if (eps.isEmpty) throw StateError('no episodes');
      var idx = widget.startIndex;
      if (widget.resumeEpisodeId != null) {
        var i = eps.indexWhere((e) => e.id == widget.resumeEpisodeId);
        if (i < 0 && widget.resumeEpisodeNumber != null) {
          i = eps.indexWhere((e) => e.number == widget.resumeEpisodeNumber);
        }
        if (i >= 0) idx = i;
      }
      if (!mounted) return;
      final opened = await launchPhonePlayback(
        context: context,
        sourceId: widget.sourceId,
        episodes: eps,
        startIndex: idx.clamp(0, eps.length - 1),
        resume: widget.resume,
        resolveSources: widget.resolveSources,
        resolveDownloadedSources: widget.resolveDownloadedSources,
        pollSources: widget.pollSources,
        resumePosition: widget.resumePosition.inMilliseconds,
        peek: widget.peek,
        showUrl: widget.showUrl,
        downloadShowId: widget.downloadShowId,
        allowDownloads: !widget.localOnly,
        showTitle: widget.showTitle,
        showDescription: widget.showDescription,
        cover: widget.cover,
        coverHeaders: widget.coverHeaders,
        loadingArtwork: widget.loadingBackdrop,
        loadingLogo: _loadingLogo,
        category: widget.category ?? 'sub',
        availableCategories: widget.availableCategories,
        history: widget.history,
        initialSource: widget.initialSource,
        malId: widget.malId,
        scrobbleTitle: widget.scrobbleTitle,
        tmdbId: widget.tmdbId,
        tmdbIsTv: widget.tmdbIsTv,
        imdbId: widget.imdbId,
        isMovie: widget.isMovie,
        // Passed untoggled: the handler yields torrents to mpv even with the
        // auto-switch toggle off (native can never play them); everything
        // else still needs the toggle. See tryOtherPlayer.
        engineFallback: _engineFallback,
        forceInitialResume: widget.engineRecovery,
        onEngineFallback: (failure) => _nativeEngineFailure = failure,
        onDocked: () {
          if (!mounted) return null;
          final route = ModalRoute.of(context);
          return route is EpisodePlayerRoute ? route.detachForDock() : null;
        },
        onMinimizing: (reveal) {
          if (!mounted) return;
          final route = ModalRoute.of(context);
          if (route is EpisodePlayerRoute) route.revealBehind(reveal);
        },
      );
      final failure = _nativeEngineFailure;
      if (mounted && failure != null) {
        await _replacePlayerEngine(
          engine: PlaybackEngine.mpv,
          episodes: failure.episodes,
          index: failure.index,
          source: failure.source,
          position: failure.position,
          category: failure.category,
        );
        return;
      }
      if (!opened) {
        if (await _recoverUnavailableNative()) return;
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.androidPlayerUnavailable)),
        );
        _leavePlayer();
        return;
      }
      _leavePlayer();
    } catch (e, st) {
      AppLogger.instance.logError(e, st);
      if (await _recoverUnavailableNative()) return;
      if (!mounted) return;
      Navigator.of(context).maybePop();
    }
  }

  Future<bool> _recoverUnavailableNative() async {
    final source = widget.initialSource;
    final index = widget.startIndex;
    if (!mounted ||
        !widget.engineRecovery ||
        !_canTryOtherPlayer ||
        source == null ||
        source.isDrm ||
        isTorrentUrl(source.url) ||
        index < 0 ||
        index >= widget.episodes.length) {
      return false;
    }
    _engineFallback.next(
      enabled: true,
      failedEngine: PlaybackEngine.nativePlayer,
      episodeUrl: widget.episodes[index].url,
      category: widget.category ?? 'sub',
      source: source,
    );
    await _replacePlayerEngine(
      engine: PlaybackEngine.mpv,
      episodes: widget.episodes,
      index: index,
      source: source,
      position: widget.resumePosition,
      category: widget.category ?? 'sub',
    );
    return true;
  }

  Future<bool> _onMpvSourceFailure(
    VideoSource source,
    Duration position,
  ) async {
    if (!mounted || _switchingEngine || !_canTryOtherPlayer) return false;
    final target = _engineFallback.next(
      enabled: true,
      failedEngine: PlaybackEngine.mpv,
      episodeUrl: _c.currentEpisode.url,
      category: _c.activeCategory,
      source: source,
    );
    if (target == null) return false;
    await _replacePlayerEngine(
      engine: target,
      episodes: _c.episodes,
      index: _c.state.currentIndex,
      source: source,
      position: position,
      category: _c.activeCategory,
    );
    return true;
  }

  Future<void> _replacePlayerEngine({
    required PlaybackEngine engine,
    required List<Episode> episodes,
    required int index,
    required VideoSource source,
    required Duration position,
    required String category,
  }) async {
    if (!mounted || _switchingEngine) return;
    _switchingEngine = true;
    _engineTeardown = Completer<void>();
    widget.onEngineChange?.call(engine, (
      episodes: episodes,
      index: index,
      source: source,
      position: position,
      category: category,
    ), _engineTeardown!.future);
  }

  /// Manual switch back to the native player from mpv. Only for sources the
  /// native engine can actually open — a torrent or DRM stays in mpv.
  bool get _canSwitchToNative {
    final active = _c.state.active;
    return widget.onEngineChange != null &&
        Platform.isAndroid &&
        !sl<AppMode>().isTv &&
        active != null &&
        !active.isDrm &&
        !isNativeBlockedTorrent(active);
  }

  Future<void> _switchToNativePlayer() async {
    final source = _c.state.active;
    if (!mounted || _switchingEngine || source == null || !_canSwitchToNative) {
      return;
    }
    await _replacePlayerEngine(
      engine: PlaybackEngine.nativePlayer,
      episodes: _c.episodes,
      index: _c.state.currentIndex,
      source: source,
      position: _c.player.state.position,
      category: _c.activeCategory,
    );
  }

  Future<void> _launchExternalThenPop() async {
    try {
      var eps = widget.episodes;
      if (eps.isEmpty && widget.episodesResolver != null) {
        eps = await widget.episodesResolver!();
      }
      if (eps.isEmpty) throw StateError('no episodes');
      var idx = widget.startIndex;
      if (widget.resumeEpisodeId != null) {
        var i = eps.indexWhere((e) => e.id == widget.resumeEpisodeId);
        if (i < 0 && widget.resumeEpisodeNumber != null) {
          i = eps.indexWhere((e) => e.number == widget.resumeEpisodeNumber);
        }
        if (i >= 0) idx = i;
      }
      final ep = eps[idx.clamp(0, eps.length - 1)];
      final sources =
          stremioSeedSources(widget.sourceId, widget.initialSource) ??
          await widget.resolveSources(ep.url);
      final prefer = widget.category == 'dub' ? AudioKind.dub : AudioKind.sub;
      final src = pickDefault(sources, prefer: prefer);
      if (src == null) throw StateError('no source');
      // A torrent can't be handed to an external player as a magnet — stream it
      // through our engine via the in-app player instead.
      if (isTorrentUrl(src.url)) {
        _initInApp();
        if (mounted) setState(() {});
        return;
      }
      // Header-gated source + a player that can't forward headers. Two cases:
      //  • DASH (.mpd): our proxy only rewrites HLS and external players can't do
      //    header-gated DASH → play in the built-in player (mpv handles it).
      //  • otherwise (remote HLS, or an extractor's own localhost proxy): hand
      //    the player our localhost proxy URL (no headers — the proxy injects
      //    them upstream).
      // Extractor-local URLs used to be passed through untouched, on the
      // assumption they were already header-injected. They aren't: those proxies
      // forward whatever UA called them, so mpv (source UA) played fine while VLC
      // (VLC/3.0.23) drew a 403 off Cloudflare and the extractor answered 500.
      // Fetching through our proxy puts the source UA back on the wire.
      // MX/Just Player (header-forwarding) and non-header-gated sources never
      // reach this branch — the unchanged direct hand-off below covers them.
      final extPkg = _chosenPlayer;
      var playUrl = src.url;
      var launchHeaders = src.headers ?? const <String, String>{};
      if (headerGatedButPlayerCant(src.headers, extPkg)) {
        if (isDashUrl(src.url)) {
          _initInApp(); // DASH → built-in (external can't do header-gated DASH)
          if (mounted) {
            setState(() {});
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(context.l10n.usingTheBuiltInPlayerForThisSource),
              ),
            );
          }
          return;
        }
        final local = await ExternalPlayer().proxyStreamUrl(
          src.url,
          src.headers!,
        );
        if (!mounted) return;
        if (local == null) {
          _initInApp(); // proxy unavailable → built-in (never a black screen)
          setState(() {});
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                context.l10n.thisSourceNeedsSpecialHeadersUsingBuiltIn,
              ),
            ),
          );
          return;
        }
        // Play the proxied URL; headers are injected upstream, so none are
        // needed on the intent (VLC/SPlayer ignore them anyway).
        playUrl = local;
        launchHeaders = const <String, String>{};
      }
      // External players give no progress callback and the in-app scrobbler
      // never runs for them — so scrobble the episode at hand-off (the only
      // reliable signal). Anime-gated + de-duped inside the service.
      final epNum = ep.number;
      if (epNum != null && epNum > 0 && epNum == epNum.truncateToDouble()) {
        sl<TrackerHub>().scrobble(
          malId: widget.malId,
          title: widget.scrobbleTitle,
          tmdbId: widget.tmdbId,
          tmdbIsTv: widget.tmdbIsTv,
          imdbId: widget.imdbId,
          episode: epNum.toInt(),
          season: ep.season,
          seasonEpisode: seasonEpisodeOf(widget.episodes, ep),
        );
      }
      final subs = src.subtitles
          .map(
            (s) => {
              'url': s.url,
              'name': s.label ?? s.lang,
              'default': s.isDefault.toString(),
            },
          )
          .toList();
      final title = [
        widget.showTitle,
        ep.title,
      ].whereType<String>().where((s) => s.isNotEmpty).join(' • ');
      final res = await ExternalPlayer().launch(
        url: playUrl,
        package: _chosenPlayer,
        title: title.isEmpty ? null : title,
        headers: launchHeaders,
        subtitles: subs,
        positionMs: 0,
      );
      if (!mounted) return;
      // If the player LAUNCHED, trust it — it took the stream. Many players
      // (VLC especially) open the video in their own task and return to us
      // immediately with no progress report, so `played` is NOT a reliable
      // failure signal; using it made the app spuriously fall back to the
      // built-in player (double playback) even while the external player was
      // playing fine. Only a genuine launch failure (not installed / no
      // activity) falls back to the built-in player.
      if (res.launched) {
        _leavePlayer();
      } else {
        _initInApp(); // not installed / no activity → built-in
        setState(() {});
      }
    } catch (_) {
      if (mounted) {
        _initInApp();
        setState(() {});
      }
    }
  }

  StreamSubscription<bool>? _completedSub;
  // Wake-lock bound to playback: screen stays on while playing OR buffering and
  // is released on pause, so a paused-and-forgotten player lets the screen time
  // out instead of burning battery at full brightness. Mirrors CloudStream.
  StreamSubscription<bool>? _playingSub;

  // Content-warnings card: asked for once per episode, when its first frame is up.
  StreamSubscription<int?>? _guideSub;
  List<ParentalWarning> _guide = const [];
  int _guideKey = 0;
  int _guideForIndex = -1;

  Future<void> _maybeShowGuide() async {
    // No content-warnings card on Windows.
    if (_windowsDesktopUi) return;
    final index = _c.state.currentIndex;
    if (_guideForIndex == index) return;
    _guideForIndex = index;
    // Anime has no IMDb entry; skip the lookup rather than guess.
    if (widget.malId != null ||
        widget.scrobbleTitle != null ||
        !sl<PlaybackPrefs>().parentalGuide) {
      return;
    }
    final found = await sl<ParentalGuideService>().warnings(
      imdbId: widget.imdbId,
      tmdbId: widget.tmdbId,
      isTv: !widget.isMovie,
    );
    if (!mounted || found.isEmpty || index != _c.state.currentIndex) return;
    setState(() {
      _guide = found;
      _guideKey++;
    });
  }

  StreamSubscription<bool>? _bufferingSub;
  bool _wakelockOn = false;

  // A DRM (clearkey CENC/DASH) source can't play in mpv, so the controller calls
  // this instead of opening it: open the ExoPlayer-backed [DrmPlayerScreen] (which
  // does clearkey natively) for this episode's sources, then leave this
  // never-played mpv screen. mpv itself is untouched — it just never opens a DRM url.
  bool _drmHandedOff = false;
  Future<void> _handoffToNativeDrm(VideoSource drm) async {
    if (_drmHandedOff)
      return; // _open can fire more than once (switch/failover)
    _drmHandedOff = true;
    await _c.player
        .pause(); // don't buffer the idle mpv player behind the DRM one
    if (!mounted) return;
    // push (NOT pushReplacement): keep this mpv screen alive underneath so its
    // dispose() — which resets phones to portrait — doesn't run mid-DRM-playback
    // and flip the DRM player out of landscape. It never opened media, so it's
    // inert. When the DRM screen closes, leave this screen too (back to Home/Detail).
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DrmPlayerScreen(
          sources: _c.state.sources,
          initial: drm,
          title: widget.showTitle,
          subtitle: _episodeLabelOrNull(),
        ),
      ),
    );
    _leavePlayer();
  }

  String? _episodeLabelOrNull() {
    final eps = _c.episodes;
    final i = _c.state.currentIndex;
    if (i < 0 || i >= eps.length) return null;
    final e = eps[i];
    return e.title.isNotEmpty ? e.title : null;
  }

  /// Finds the finished download of [episode] so playback can fall back to it
  /// when every online option fails. Matching is exact (episode url, then
  /// catalogue ids plus episode number); a different show or audio cut is never
  /// returned. Null when nothing suitable is saved.
  Future<List<VideoSource>?> _findLocalDownload(Episode episode) async {
    if (!sl.isRegistered<DownloadManager>()) return null;
    final record = await sl<DownloadManager>().finishedForEpisode(
      sourceId: widget.sourceId,
      // The player does not know the show's own id, so the lookup relies on the
      // episode url, catalogue ids and episode number instead.
      showId: '',
      episodeId: episode.id,
      episodeUrl: episode.url,
      malId: widget.malId,
      tmdbId: widget.tmdbId,
      tmdbIsTv: widget.tmdbIsTv,
      episodeNumber: episode.number,
      category: widget.category,
      season: episode.season,
    );
    return record == null ? null : [downloadedVideoSource(record)];
  }

  /// Asks whether to switch to the downloaded copy (setting "ask").
  Future<bool> _confirmLocalFallback() async {
    if (!mounted) return false;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Playback keeps failing'),
        content: const Text(
          'You have this episode downloaded. Play the downloaded copy instead?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('Keep trying'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Play download'),
          ),
        ],
      ),
    );
    return accepted ?? false;
  }

  void _startSession(List<Episode> eps, int startIndex) {
    final adopted = _adopted;
    if (adopted != null) {
      // Windows: take the floating mini player's live session over (expand)
      // and point its page questions at this page.
      // This page owns the playback now; the floating manager no longer
      // has to close it if the page goes away early.
      adopted.adopted = true;
      _c = adopted.cubit
        ..rebindScreenCallbacks(
          onDrmSource: _handoffToNativeDrm,
          localDownloadFinder: _findLocalDownload,
          confirmLocalFallback: _confirmLocalFallback,
        );
      // Already playing: the length is known now, not only on the next
      // duration change.
      _duration = _c.player.state.duration;
      // The card's video released its share of the wake lock as it went
      // away; take it again on the next frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _c.isClosed) return;
        _wakelockOn = false;
        _syncWakelock();
      });
    } else {
      _c = _newSession(eps, startIndex);
    }
    _wireSession();
  }

  /// A fresh player session for [eps], opening [startIndex].
  PlayerCubit _newSession(List<Episode> eps, int startIndex) {
    return PlayerCubit(
      sourceId: widget.sourceId,
      episodes: eps,
      resume: widget.resume,
      resolveSources: widget.resolveSources,
      resolveDownloadedSources: widget.resolveDownloadedSources,
      localOnly: widget.localOnly,
      pollSources: widget.pollSources,
      dio: sl<Dio>(),
      history: widget.history,
      showTitle: widget.showTitle,
      cover: widget.cover,
      coverHeaders: widget.coverHeaders,
      showUrl: widget.showUrl,
      category: widget.category,
      malId: widget.malId,
      scrobbleTitle: widget.scrobbleTitle,
      tmdbId: widget.tmdbId,
      tmdbIsTv: widget.tmdbIsTv,
      imdbId: widget.imdbId,
      peek: widget.peek,
      availableCategories: widget.availableCategories,
      initialResume: widget.resumePosition,
      initialSource: widget.initialSource,
      onDrmSource: _handoffToNativeDrm,
      localDownloadFinder: _findLocalDownload,
      confirmLocalFallback: _confirmLocalFallback,
      onSourceFailure: _canTryOtherPlayer ? _onMpvSourceFailure : null,
      engineFallback: _canTryOtherPlayer ? _engineFallback : null,
      forceInitialResume: widget.engineRecovery,
    )..init(startIndex);
  }

  /// Hooks this page up to its player session (new or taken over).
  void _wireSession() {
    // Windows (player-10): the media Stop key from the Windows media overlay
    // closes the player, same as the focused Stop key below.
    if (_windowsDesktopUi) _c.onDesktopMediaStop = _desktopMediaStop;

    // Bind the wake-lock to playback now that the player exists: on while
    // playing/buffering, released on pause. Set up here (not _initInApp) because
    // _c isn't built until this point.
    _playingSub = _c.player.stream.playing.listen((_) => _syncWakelock());
    _guideSub = _c.player.stream.width.listen((w) {
      if ((w ?? 0) > 0) _maybeShowGuide();
    });
    _bufferingSub = _c.player.stream.buffering.listen((_) => _syncWakelock());
    _syncWakelock();
    // Anime4K switched itself off (mpv couldn't run the shaders): refresh the
    // enhance control and tell the user on either layout.
    _c.shaderFallbackRev.addListener(_onShaderFallback);
    // Windows: episode names looked up in the background redraw the header.
    if (_windowsDesktopUi) _c.episodeTitlesRev.addListener(_onEpisodeTitles);

    _room.attachPlayer(
      localPosition: () => _c.player.state.position,
      onApplyRemote: (playing, pos, rate) =>
          _c.applyRemote(playing: playing, position: pos, rate: rate),
      onEpisodeChange: (r) {
        // Follow the host to their episode within the show we already loaded.
        // Position is then re-synced by the controller's applyRemote tick, so
        // we only need to switch episodes here. Cross-show following is out of
        // scope for v1 — if no episode matches the room state, do nothing.
        var i = _c.episodes.indexWhere((e) => e.id == r.episodeId);
        if (i < 0 && r.episodeNumber != null) {
          i = _c.episodes.indexWhere((e) => e.number == r.episodeNumber);
        }
        if (i >= 0 && i != _c.state.currentIndex)
          _c.openEpisode(i, fromRoom: true);
      },
      content: {
        'sourceId': _c.sourceId,
        'sourceLabel': widget.showTitle ?? '',
        'showUrl': widget.showUrl ?? '',
        'showTitle': widget.showTitle ?? '',
        'cover': widget.cover ?? '',
        'episodeId': _c.currentEpisode.id,
        'episodeNumber': _c.currentEpisode.number,
        'episodeUrl': _c.currentEpisode.url,
        'category': widget.category ?? 'sub',
        'malId': widget.malId,
        'tmdbId': widget.tmdbId,
        'positionMs': _c.player.state.position.inMilliseconds,
      },
    );
    _wireRoom(_room);
    if (widget.joinRoomCode != null && _adopted == null) {
      _room.join(widget.joinRoomCode!);
    }

    // Drive the "Up next" card on episode completion (the controller no longer
    // auto-advances; we show a 5s countdown card instead).
    _completedSub = _c.player.stream.completed.listen((done) {
      if (done) _onEpisodeComplete();
    });
    if (mounted) setState(() => _ready = true);
    if (_presentation == PlayerPresentation.watchPage) {
      _startAmbientSampler();
    }
    _scheduleHide();
  }

  /// Windows: episode names arrived after the player opened; rebuild so the
  /// top bar and the watch page show them.
  void _onEpisodeTitles() {
    if (mounted) setState(() {});
  }

  /// The full player already shows the controller's toast; the watch page
  /// has no toast layer, so it gets a snackbar instead.
  void _onShaderFallback() {
    if (!mounted) return;
    setState(() {});
    if (_presentation == PlayerPresentation.watchPage) {
      ScaffoldMessenger.maybeOf(context)
        ?..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(_c.shaderFallbackMessage),
            behavior: SnackBarBehavior.floating,
          ),
        );
    }
  }

  void _wireRoom(WatchTogetherController room) {
    if (!WatchTogetherController.isEnabled) return;
    _roomListener = () {
      _c.roomRole = room.role;
      if (mounted) setState(() {});
    };
    room.addListener(_roomListener);
    _attached = true;
    _c.onLocalPlayback = (event, pos) {
      switch (event) {
        case 'play':
          room.broadcastPlay(pos);
          break;
        case 'pause':
          room.broadcastPause(pos);
          break;
        case 'seek':
          room.broadcastSeek(pos);
          break;
        case 'episode':
          final ep = _c.currentEpisode;
          room.broadcastEpisode(
            episodeId: ep.id,
            number: ep.number,
            episodeUrl: ep.url,
          );
          break;
      }
    };
  }

  Future<void> _resolveThenStart() async {
    try {
      final eps = await widget.episodesResolver!();
      if (!mounted) return;
      if (eps.isEmpty) {
        _failJoinOrPop();
        return;
      }
      var idx = 0;
      if (widget.resumeEpisodeId != null) {
        var i = eps.indexWhere((e) => e.id == widget.resumeEpisodeId);
        if (i < 0 && widget.resumeEpisodeNumber != null) {
          i = eps.indexWhere((e) => e.number == widget.resumeEpisodeNumber);
        }
        if (i >= 0) idx = i;
      }
      _startSession(eps, idx);
    } catch (_) {
      if (mounted) _failJoinOrPop();
    }
  }

  /// When a Watch Together join can't resolve the room's source on this device
  /// (e.g. it's a CloudStream plugin the joiner hasn't installed), show a clear
  /// message rather than silently bouncing back. A normal launch keeps the pop.
  ///
  /// Two distinct cases:
  ///  - Source NOT installed → guide the user to install it.
  ///  - Source IS installed but episode resolution returned empty/failed →
  ///    transient failure message (provider-side issue, not a missing source).
  void _failJoinOrPop() {
    if (widget.joinRoomCode != null) {
      final sourceInstalled = sl<SourceRepository>().hasSource(widget.sourceId);
      setState(
        () => _loadError = sourceInstalled
            ? "Couldn't load this show right now.\n\n"
                  "The source is available on your device, but the episode list "
                  'came back empty. Tap Back and try again.'
            : "Couldn't open this room's video source on your device.\n\n"
                  "The host is watching on a source you don't have installed. Add it "
                  'from Settings → Add CloudStream repository, or ask the host to use a '
                  'built-in source.',
      );
    } else {
      _leavePlayer();
    }
  }

  // Last back press for the "double back to exit" close mode.
  DateTime? _lastBackPress;

  // Imperative "leave the player now". Uses pop() (not maybePop) so it slips
  // past the close-confirmation PopScope — for programmatic exits (external /
  // DRM handoff, load failure) and once the user has confirmed a close.
  void _leavePlayer() {
    if (!mounted) return;
    if (_docked) {
      dockedPlayer.value = null;
      return;
    }
    final nav = Navigator.of(context);
    if (nav.canPop()) nav.pop();
  }

  // A user-initiated close (back button, system back, cast-panel back). Applies
  // the Settings → Playback → Close confirmation choice: 'direct' never reaches
  // here (PopScope lets it pop straight through); 'confirm' asks first;
  // 'double_back' (default) needs a second back within 2s.
  Future<void> _handleCloseRequest() async {
    // Nothing playing yet — the "Finding…" spinner has no close to confirm.
    // Leaving must be instant, not gated behind double-back/confirm.
    if (_c.state.loadingSources) {
      _leavePlayer();
      return;
    }
    switch (sl<PlaybackPrefs>().closeConfirmation) {
      case 'confirm':
        final ok = await AppDialog.confirm(
          context,
          title: context.l10n.closeVideo,
          message: context.l10n.areYouSureYouWantToCloseTheVideo,
          confirmLabel: context.l10n.close,
        );
        if (ok == true) _leavePlayer();
      case 'direct':
        _leavePlayer();
      default: // 'double_back'
        final now = DateTime.now();
        if (_lastBackPress != null &&
            now.difference(_lastBackPress!) < const Duration(seconds: 2)) {
          _leavePlayer();
          return;
        }
        _lastBackPress = now;
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(
              // A PC has no BACK key: name what it actually presses.
              content: Text(
                _windowsDesktopUi
                    ? kWindowsPressAgainToClose
                    : context.l10n.pressBackAgainToExit,
              ),
              duration: Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
    }
  }

  @override
  void dispose() {
    _fullscreenRotationPull.dispose();
    _minimizeRequests.dispose();
    // Stop following full screen before the restore below changes it.
    DesktopWindow.fullscreen.removeListener(_onDesktopFullScreenChanged);
    // Windows: restore the window's fullscreen state from before the player
    // (back button, end of playback, mouse back: every exit lands here).
    // The native setter is idempotent, so this is safe when already windowed.
    if (Platform.isWindows && _windowFullscreenOnOpen != true) {
      unawaited(DesktopWindow.setFullscreen(false).catchError((Object _) {}));
    }
    // Windows: leaving the player from the mini window restores the normal
    // window (size, place and the user's own always-on-top choice).
    DesktopWindow.miniPlayer.removeListener(_onDesktopWindowModeChanged);
    DesktopWindow.alwaysOnTop.removeListener(_onDesktopWindowModeChanged);
    if (_windowsDesktopUi && DesktopWindow.miniPlayer.value) {
      unawaited(DesktopWindow.exitMiniPlayer());
    }
    _watchHud.dispose();
    _orientationTurns?.cancel();
    AppLogger.instance.log(
      '[player-route] dispose ready=$_ready '
      'loading=${_ready ? _c.state.loadingSources : 'uninitialized'} '
      'active=${_ready ? _c.state.active?.label ?? _c.state.active?.url : 'none'} '
      'deadEnd=$_handlingDeadEnd',
    );
    // Leaving before a source answered: stop the sweep instead of letting it
    // ask the rest of the list. Those calls run on the UI isolate, so they
    // went on blocking a screen that no longer exists — see
    // [PlaybackResolver.abortSweeps]. A no-op when nothing is sweeping, which
    // is every normal exit.
    // Windows: not when the video went to the floating mini player; its
    // session may still be finding a source.
    if (!_handedOff && sl.isRegistered<PlaybackResolver>()) {
      sl<PlaybackResolver>().abortSweeps();
    }
    _hideTimer?.cancel();
    _showTimer?.cancel();
    _seekLabelTimer?.cancel();
    _seekDebounceTimer?.cancel();
    _hudTimer?.cancel();
    _upNextTimer?.cancel();
    _megaFlashTimer?.cancel();
    _sleepTimer?.cancel();
    _completedSub?.cancel();
    _playingSub?.cancel();
    _guideSub?.cancel();
    _stopAmbientSampler();
    _ambientFrames.close();
    _bufferingSub?.cancel();
    if (_ready) {
      // The cubit may already have disposed its notifier.
      try {
        _c.shaderFallbackRev.removeListener(_onShaderFallback);
        if (_windowsDesktopUi) {
          _c.episodeTitlesRev.removeListener(_onEpisodeTitles);
        }
      } catch (_) {}
    }
    _pipSub?.cancel();
    for (final s in _pipStateSubs) {
      s.cancel();
    }
    _pipStateSubs.clear();
    sl<CastController>().removeListener(_onCastStateChanged);
    // Disarm auto-PiP so leaving the closed player can't trigger it, and drop
    // the handler so a stray window button can't reach a dead controller.
    if (_pipSupported && Platform.isIOS) {
      _iosPipPlaying?.cancel();
      _iosPipChannel.setMethodCallHandler(null);
      _iosPipChannel.invokeMethod<void>('stop').catchError((_) {});
    } else if (_pipSupported) {
      _pipChannel.setMethodCallHandler(null);
      _pipChannel.invokeMethod('setAutoPip', false);
    }
    // Hand brightness back to the system when leaving the player.
    if (_gesturesEnabled) {
      ScreenBrightness.instance.resetApplicationScreenBrightness().catchError(
        (_) {},
      );
      // Re-enable the OS volume bar for the rest of the app.
      FlutterVolumeController.updateShowSystemUI(true);
    }
    // Windows: a video handed to the floating mini player keeps playing, so
    // its wake lock, session and lease stay with the card (it closes them).
    if (!_handedOff) WakelockPlus.disable();
    final routeLease = _routeTeardownLease;
    if (_handedOff) {
      routeLease?.release(); // already moved to the card; null here
    } else if (_ready) {
      _c.close();
      unawaited(
        _c.nativeTeardown.whenComplete(() {
          routeLease?.release();
          _engineTeardown?.complete();
        }),
      );
    } else {
      routeLease?.release();
      _engineTeardown?.complete();
    }
    // Detach from the app-level party controller (nulls out player hooks and,
    // if this client is host, marks the room lobby). Does NOT leave the party —
    // closing the player keeps the party alive in the background.
    if (_attached) {
      _room.removeListener(_roomListener);
      // The floating card keeps the room following this playback.
      if (!_handedOff) _room.detachPlayer();
    }
    // On TV the app is always landscape — restoring portrait here (correct for
    // phones) would squish the 10-foot layout into a narrow strip after exiting
    // the player. So on TV we restore landscape; phones keep portrait as before.
    SystemChrome.setPreferredOrientations(
      sl<AppMode>().isTv
          ? const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ]
          : const [DeviceOrientation.portraitUp],
    );
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  // ── Controls visibility ─────────────────────────────────────────────────

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      // Don't hide while paused (no auto-hide when not playing).
      if (mounted && _c.player.state.playing) {
        setState(() => _controlsVisible = false);
      }
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleHide();
  }

  /// Keep controls up and reset the auto-hide timer after any interaction.
  void _bumpControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _scheduleHide();
  }

  // ── Windows keyboard / wheel feedback ──────────────────────────────────

  /// Windows: one volume step from Up/Down or the wheel over the video,
  /// with the volume indicator so the change is visible even when the
  /// controls are hidden.
  void _desktopVolumeStep(double delta) {
    if (!_ready || _c.isClosed) return;
    // The cubit keeps the 0-100 user level and re-applies the boost.
    _showDesktopVolume(_c.stepUserVolume(delta));
  }

  /// Windows (player-10): the media Stop key / overlay button. Closes the
  /// player only while its route is on top; with a menu or dialog open over
  /// it (or another page pushed above) a blind pop would close that instead,
  /// so it just pauses then.
  void _desktopMediaStop() {
    if (!mounted || _c.isClosed) return;
    if (ModalRoute.of(context)?.isCurrent ?? true) {
      Navigator.of(context).maybePop();
    } else if (_c.player.state.playing) {
      _c.togglePlay();
    }
  }

  /// Windows: M mutes, and unmutes back to the level from before.
  void _desktopToggleMute() {
    if (!_ready || _c.isClosed) return;
    _showDesktopVolume(_c.toggleUserMute());
  }

  /// Shows [volume] (0..100): the watch page's pill there, the side-rail
  /// volume HUD (the one the phone swipe uses) in the full player.
  void _showDesktopVolume(double volume) {
    if (!_windowsDesktopUi) return; // phone keeps its swipe-only HUD
    if (_presentation == PlayerPresentation.watchPage) {
      _watchHud.showVolume(volume);
      return;
    }
    _hudTimer?.cancel();
    setState(() {
      _hudVisible = true;
      // The HUD runs 0..200% (phone boost range); 100% volume = half.
      _hudValue = (volume / 200).clamp(0.0, 1.0);
      _hudIsBrightness = false;
    });
    _hudTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _hudVisible = false);
    });
  }

  /// Windows: a keyboard / mouse-button seek, plus feedback: the watch
  /// page's pill, or the full player's double-tap seek indicator with the
  /// running total (−10s, −20s…) while presses keep coming.
  void _desktopSeek(int seconds) {
    if (!_ready || _c.isClosed || seconds == 0) return;
    _c.seekBy(Duration(seconds: seconds));
    if (!_windowsDesktopUi) return;
    if (_presentation == PlayerPresentation.watchPage) {
      _watchHud.showSeek(seconds);
      return;
    }
    final dir = seconds.sign;
    _seekLabelTimer?.cancel();
    setState(() {
      if (_seekSide != dir) _seekAccum = 0;
      _seekSide = dir;
      _seekAccum += seconds.abs();
      _seekTick++; // re-key so the indicator replays per press
    });
    _seekLabelTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) {
        setState(() {
          _seekSide = 0;
          _seekAccum = 0;
        });
      }
    });
  }

  /// Windows S key: skips the AniSkip interval under the playhead (same
  /// target as the Skip button); does nothing outside one.
  void _desktopSkip() {
    if (!_ready || _c.isClosed) return;
    if (_c.skipCurrentInterval()) _bumpControls();
  }

  /// Windows [ / ] keys: one speed step slower / faster (remembered like a
  /// pick from the speed menu), with a short toast naming the new rate.
  void _desktopSpeedStep(int dir) {
    if (!_ready || _c.isClosed) return;
    final next = _c.stepSpeed(dir);
    showAppToast(context, '${next}x');
  }

  /// Windows C key: subtitles on / off for this session, with a toast.
  Future<void> _desktopToggleSubtitles() async {
    if (!_ready || _c.isClosed) return;
    final on = await _c.toggleSubtitles();
    if (mounted) {
      showAppToast(
        context,
        on ? context.l10n.subtitlesOn : context.l10n.subtitlesOff,
      );
    }
  }

  /// Windows G / H keys: subtitle delay one step earlier / later.
  void _desktopSubtitleDelay(int dir) {
    if (!_ready || _c.isClosed) return;
    final ms = _c.nudgeSubtitleDelay(dir).inMilliseconds;
    final sign = ms > 0 ? '+' : '';
    showAppToast(context, context.l10n.subtitleDelayMs('$sign$ms'));
  }

  /// Title handed to an external player: show and episode, when known.
  String? get _externalPlayerTitle {
    final parts = [
      widget.showTitle,
      _c.currentEpisode.title,
    ].whereType<String>().where((s) => s.trim().isNotEmpty).toList();
    return parts.isEmpty ? null : parts.join(' • ');
  }

  /// Windows: opens the current stream (with its headers) in an installed
  /// desktop player, and pauses the built-in one once that player started.
  Future<void> _openInDesktopPlayer(DesktopExternalPlayerApp app) async {
    final url = _c.previewUri;
    if (url == null || url.trim().isEmpty) return;
    final ok = await DesktopExternalPlayers.launch(
      app,
      url: url,
      headers: _c.previewHeaders,
      title: _externalPlayerTitle,
    );
    if (ok && !_c.isClosed && _c.player.state.playing) _c.togglePlay();
    if (mounted) {
      showAppToast(
        context,
        ok
            ? context.l10n.openedInApp(app.label)
            : context.l10n.couldNotStartApp(app.label),
      );
    }
  }

  // ── Windows mini player / always on top / context menu ─────────────────

  /// Windows: the layout the viewer was in when the window went full screen
  /// (watch page or theatre), so leaving full screen goes back to it. Null
  /// while not in full screen, or when full screen was already on when the
  /// player opened.
  PlayerPresentation? _presentationBeforeFullScreen;

  /// Windows: switches the layout without restarting playback. Before the
  /// player session exists only the flag changes (nothing to resize yet).
  void _applyDesktopLayout(PlayerPresentation next) {
    if (!mounted || next == _presentation) return;
    if (!_ready) {
      setState(() => _presentation = next);
      return;
    }
    if (next == PlayerPresentation.watchPage) {
      _enterWatchPage();
    } else {
      _enterFullscreen();
    }
  }

  /// Windows: the window went in or out of full screen, by any path (F,
  /// F11, the buttons, double-click, Esc, the runner). Full screen always
  /// shows the theatre layout; leaving it returns to the layout from before
  /// (the watch page when full screen was started there).
  void _onDesktopFullScreenChanged() {
    if (!mounted || !_windowsDesktopUi) return;
    final next = desktopFullScreenLayout(
      fullScreen: DesktopWindow.fullscreen.value,
      current: _presentation,
      before: _presentationBeforeFullScreen,
    );
    _presentationBeforeFullScreen = next.before;
    _applyDesktopLayout(next.presentation);
    // Same layout (theatre <-> full screen): still redraw the bar's tips.
    if (mounted) setState(() {});
  }

  /// Windows: the window was already full screen when the player opened.
  /// Switches to the theatre layout and remembers the current one (the
  /// watch page) for when full screen is left. Does nothing once a layout
  /// has been remembered, so it runs at most once.
  void _showFullScreenLayoutOnOpen() {
    if (!mounted || !_windowsDesktopUi) return;
    if (_presentationBeforeFullScreen != null) return;
    if (_presentation == PlayerPresentation.fullscreen) return;
    final next = desktopFullScreenLayout(
      fullScreen: true,
      current: _presentation,
    );
    _presentationBeforeFullScreen = next.before;
    _applyDesktopLayout(next.presentation);
    if (mounted) setState(() {});
  }

  /// Windows: full screen on / off from the watch page or theatre buttons.
  /// The layout follows through [_onDesktopFullScreenChanged].
  void _toggleDesktopFullScreen() {
    if (!_windowsDesktopUi) return;
    unawaited(DesktopWindow.toggleFullscreen().catchError((Object _) {}));
  }

  /// Windows: theatre mode on / off (the T key and the theatre buttons).
  /// From full screen it leaves full screen and stays in theatre mode, so
  /// Esc / T once more returns to the watch page.
  void _toggleDesktopTheatre() {
    if (!_windowsDesktopUi || !_ready) return;
    if (DesktopWindow.fullscreen.value) {
      // Leaving full screen should land in theatre, not further back.
      _presentationBeforeFullScreen = PlayerPresentation.fullscreen;
      unawaited(DesktopWindow.exitFullscreen().catchError((Object _) => false));
      return;
    }
    if (_presentation == PlayerPresentation.watchPage) {
      _enterFullscreen();
    } else {
      _enterWatchPage();
    }
    _bumpControls();
  }

  /// Windows: the mini player button (every layout), Ctrl+M and the menus.
  /// Closes this page and keeps the SAME playback going in the small card
  /// that floats above the app (desktop_floating_player.dart), so the viewer
  /// can browse while it plays. Nothing restarts. Leaving the page puts a
  /// full screen window back the way it was before the player (dispose).
  ///
  /// The runner's window mode (the whole window shrunk and pinned above
  /// other apps) is picture-in-picture instead: see [_toggleDesktopPip].
  void _popOutToFloatingPlayer() {
    _tryPopOutToFloatingPlayer();
  }

  /// The body of [_popOutToFloatingPlayer]. Returns true when the video was
  /// handed to the floating card and this page popped, false when it stayed
  /// here (so [_openShowPageWithMiniPlayer] knows whether to fall back).
  bool _tryPopOutToFloatingPlayer() {
    if (!_windowsDesktopUi || !mounted || !_ready || _c.isClosed) return false;
    if (_handedOff) return false;
    final nav = Navigator.of(context);
    final route = ModalRoute.of(context);
    // Nothing under this page to go back to: keep playing here.
    if (route == null || !route.isActive || route.isFirst) return false;
    // A Watch Together viewer stays on the synced player: that page may
    // only be left through Leave, and the room moves it around itself (it
    // replaces or pops it when the host changes episode).
    if (_attached && _room.room != null && !_room.isHost) return false;
    // Close a menu or panel still open above this page first.
    if (!route.isCurrent) nav.popUntil((r) => r == route);
    // Leftovers of the old window mini player, should one still be open.
    if (DesktopWindow.miniPlayer.value) {
      unawaited(DesktopWindow.exitMiniPlayer().catchError((Object _) {}));
    }
    final fullScreen = DesktopWindow.fullscreen.value;
    final layout = fullScreen
        ? (_presentationBeforeFullScreen ?? _presentation)
        : _presentation;
    // The page's own end-of-episode jobs stop here; the card plays the next
    // episode itself. A sleep timer does not carry over.
    // The "Up next" countdown was already showing: the episode has ended
    // and the card will not see that again, so move on to the next one now.
    if (_upNext && _c.hasPlayableNext) unawaited(_c.playNext(auto: true));
    _upNextTimer?.cancel();
    _sleepTimer?.cancel();
    _completedSub?.cancel();
    _completedSub = null;
    // This page is going away, so its questions go with it: a DRM source
    // now fails the normal way (the card shows the error line) and the
    // "play the download instead?" prompt is not asked. The download lookup
    // only reads this page's settings, so it stays.
    _c.rebindScreenCallbacks(
      onDrmSource: null,
      localDownloadFinder: _findLocalDownload,
      confirmLocalFallback: null,
    );
    _handedOff = true;
    final lease = _routeTeardownLease;
    _routeTeardownLease = null;
    unawaited(
      DesktopFloatingPlayer.instance.adopt(
        FloatingPlayback(
          cubit: _c,
          reopen: widget.adopting,
          layout: layout,
          fullScreen: fullScreen,
          lease: lease,
          roomAttached: _attached,
          title: widget.showTitle ?? _episodeLabelOrNull(),
        ),
      ),
    );
    // pop(), not maybePop(): slips past the close confirmation (PopScope),
    // which is about stopping the video, and this does not stop it.
    nav.pop();
    return true;
  }

  /// Windows: pins / unpins the window above other windows.
  Future<void> _toggleAlwaysOnTop() =>
      DesktopWindow.setAlwaysOnTop(!DesktopWindow.alwaysOnTop.value);

  /// Windows: the picture-in-picture buttons, I and the video menu. Turns
  /// the app window into a small borderless video that floats above every
  /// other window (DesktopWindow.enterPictureInPicture), or back. It is the
  /// same window and the same player, so the video goes on where it was;
  /// leaving gives the window back its size, place and maximised state, and
  /// the page comes back in the layout it had (watch page or theatre).
  void _toggleDesktopPip() {
    if (!_windowsDesktopUi || !mounted) return;
    if (DesktopWindow.pictureInPicture.value) {
      unawaited(DesktopWindow.exitPictureInPicture());
      return;
    }
    if (_c.isClosed) return;
    // A menu, sheet or panel still open above the player would not fit in
    // the small window: close it first.
    final route = ModalRoute.of(context);
    if (route != null && route.isActive && !route.isCurrent) {
      Navigator.of(context).popUntil((r) => r == route);
    }
    unawaited(DesktopWindow.enterPictureInPicture());
    _bumpControls();
  }

  /// Windows picture-in-picture close button: brings the full window back,
  /// then leaves the player the normal way (close confirmation included).
  Future<void> _closeFromDesktopPip() async {
    await DesktopWindow.exitPictureInPicture();
    if (!mounted) return;
    unawaited(Navigator.of(context).maybePop());
  }

  /// Rebuilds the player when the window mode changes (always on top, or
  /// picture-in-picture on / off: the small window shows only the video and
  /// [DesktopPipControls]; leaving brings the page's own layout back).
  void _onDesktopWindowModeChanged() {
    if (!mounted) return;
    setState(() {});
  }

  /// The keys bound to a player shortcut, for the menu's hint column
  /// (honours remaps); null when nothing is bound.
  String? _shortcutHint(String id) {
    final keys = DesktopShortcuts.activatorsFor(id);
    return keys.isEmpty ? null : DesktopShortcuts.describe(keys.first);
  }

  /// Windows: right-click menu over the video, at the pointer, in both the
  /// full player and the theater page. Replaces the old right-click that
  /// paused and pushed the whole Settings screen.
  Future<void> _showDesktopVideoMenu(Offset at) async {
    if (!_windowsDesktopUi || !mounted || !_ready || _c.isClosed) return;
    final l10n = context.l10n;
    const rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0];
    final rate = _c.player.state.rate;
    final playing = _c.player.state.playing;
    // The playable stream (what the More panel copies / hands on too).
    final url = _c.previewUri;
    final canCopy = url != null && url.trim().isNotEmpty;
    // Installed mpv / VLC / MPC-HC; cached after the first look.
    final players = canCopy
        ? await DesktopExternalPlayers.detect()
        : const <DesktopExternalPlayerApp>[];
    if (!mounted || _c.isClosed) return;
    await showDesktopContextMenu<void>(
      context,
      position: at,
      items: [
        DesktopMenuItem(
          label: playing ? l10n.pause : l10n.play,
          icon: playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          shortcut: _shortcutHint('player.playPause'),
          onTap: _c.togglePlay,
        ),
        const DesktopMenuItem.divider(),
        DesktopMenuItem(
          label: l10n.playbackSpeed,
          icon: Icons.speed_rounded,
          submenu: [
            for (final r in rates)
              DesktopMenuItem(
                label: r == 1.0 ? l10n.normalSpeed : '${r}x',
                checked: (rate - r).abs() < 0.01,
                onTap: () => _c.setRateRemembered(r),
              ),
          ],
        ),
        DesktopMenuItem(
          label: l10n.audio,
          icon: Icons.headphones_rounded,
          onTap: () => _openAudioSubsSheet(focus: AudioSubsFocus.audio),
        ),
        DesktopMenuItem(
          label: l10n.subtitles,
          icon: Icons.closed_caption_rounded,
          shortcut: _shortcutHint('player.subtitles'),
          onTap: () => _openAudioSubsSheet(focus: AudioSubsFocus.subtitles),
        ),
        DesktopMenuItem(
          label: context.l10n.aspectRatio,
          icon: Icons.aspect_ratio_rounded,
          submenu: [
            for (var i = 0; i < _fits.length; i++)
              DesktopMenuItem(
                label: _fits[i].$2,
                checked: i == _fitIndex,
                onTap: () {
                  if (mounted) setState(() => _fitIndex = i);
                },
              ),
          ],
        ),
        const DesktopMenuItem.divider(),
        DesktopMenuItem(
          label: context.l10n.screenshot,
          icon: Icons.photo_camera_outlined,
          onTap: _captureScreenshot,
        ),
        DesktopMenuItem(
          label: context.l10n.copyStreamLink,
          icon: Icons.link_rounded,
          enabled: canCopy,
          onTap: canCopy
              ? () => copyStreamLinkWithHeaders(context, url, _c.previewHeaders)
              : null,
        ),
        DesktopMenuItem(
          label: context.l10n.openInExternalPlayer,
          icon: Icons.open_in_new_rounded,
          enabled: canCopy,
          submenu: [
            for (final app in players)
              DesktopMenuItem(
                label: app.label,
                onTap: () => _openInDesktopPlayer(app),
              ),
            if (players.isEmpty)
              DesktopMenuItem(
                label: context.l10n.noExternalPlayerFound,
                enabled: false,
              ),
          ],
        ),
        DesktopMenuItem(
          label: l10n.nextEpisode,
          icon: Icons.skip_next_rounded,
          shortcut: _shortcutHint('player.nextEpisode'),
          enabled: _c.hasPlayableNext,
          onTap: () => _c.playNext(),
        ),
        const DesktopMenuItem.divider(),
        // Theatre mode: ticked while the player fills the app window.
        DesktopMenuItem(
          label: context.l10n.theatreMode,
          icon: Icons.crop_7_5_rounded,
          checked: _presentation == PlayerPresentation.fullscreen,
          shortcut: _shortcutHint('player.theatre'),
          onTap: _toggleDesktopTheatre,
        ),
        DesktopMenuItem(
          label: context.l10n.shortcutPlayerMiniPlayer,
          icon: Icons.picture_in_picture_alt_rounded,
          shortcut: _shortcutHint('player.miniPlayer'),
          onTap: _popOutToFloatingPlayer,
        ),
        // Picture-in-picture: ticked while the window is the floating video.
        DesktopMenuItem(
          label: context.l10n.pictureInPicture,
          icon: Icons.picture_in_picture_rounded,
          checked: DesktopWindow.pictureInPicture.value,
          shortcut: _shortcutHint('player.pictureInPicture'),
          onTap: _toggleDesktopPip,
        ),
        DesktopMenuItem(
          label: context.l10n.alwaysOnTop,
          icon: Icons.push_pin_outlined,
          checked: DesktopWindow.alwaysOnTop.value,
          shortcut: _shortcutHint('player.alwaysOnTop'),
          onTap: _toggleAlwaysOnTop,
        ),
        const DesktopMenuItem.divider(),
        DesktopMenuItem(
          label: context.l10n.playerSettings,
          icon: Icons.settings_outlined,
          onTap: _openSettings,
        ),
      ],
    );
  }

  /// Windows picture-in-picture: hover-only controls sized for the small
  /// floating window (back to app, close, back / play-pause / forward 10 s,
  /// seek bar). The full overlay does not fit there.
  Widget _desktopMiniControls() => DesktopPipControls(
    visible: _controlsVisible,
    playingStream: _c.player.stream.playing,
    initialPlaying: _c.player.state.playing,
    onTogglePlay: _c.togglePlay,
    onSeekBy: (seconds) {
      if (!_c.isClosed) _c.seekBy(Duration(seconds: seconds));
    },
    onBackToApp: () => unawaited(DesktopWindow.exitPictureInPicture()),
    onClose: () => unawaited(_closeFromDesktopPip()),
    onInteract: _bumpControls,
    seekBar: StreamBuilder<Duration>(
      stream: _c.player.stream.duration,
      initialData: _c.player.state.duration,
      builder: (context, d) => PlayerSeekBar(
        controller: _c,
        duration: d.data ?? Duration.zero,
        onInteract: _bumpControls,
        showTime: false,
      ),
    ),
  );

  /// A tap landing on one of the three zones — sorts "toggle the controls" from
  /// "start a double-tap seek" without a recognizer stalling the arena.
  ///
  /// Hide and show are handled differently on purpose. Hiding runs on the spot:
  /// it's the direction you feel, and if the tap turns out to be a seek then
  /// hidden is where the bars wanted to be anyway. Showing waits out
  /// [_tapBurstWindow] first, because a reveal that the next tap has to take
  /// back is the blink you see mid-jump. The centre zone can't seek, so it
  /// skips the wait entirely and is instant both ways.
  void _tapZone(int dir) {
    final now = DateTime.now();
    final last = _lastZoneTapAt;
    final chained =
        last != null &&
        _lastZoneTapSide == dir &&
        now.difference(last) < _tapBurstWindow;
    _lastZoneTapAt = now;
    _lastZoneTapSide = dir;
    _zoneTapCount = chained ? _zoneTapCount + 1 : 1;

    if (dir == 0) {
      _cancelPendingShow();
      _toggleControls();
      return;
    }
    // Second (or later) tap on the same side: a seek. Rapid taps keep stacking
    // (−10s, −20s…) YouTube-style via _accumSeek.
    if (_zoneTapCount >= 2) {
      _cancelPendingShow();
      _seekZone(dir);
      return;
    }
    if (_controlsVisible) {
      _toggleControls();
    } else {
      _showTimer?.cancel();
      _showTimer = Timer(_tapBurstWindow, () {
        if (mounted) _bumpControls();
      });
    }
  }

  void _cancelPendingShow() {
    _showTimer?.cancel();
    _showTimer = null;
  }

  /// Double-tap one side to seek; rapid taps accumulate (−10s, −20s, −30s…)
  /// and the indicator shows on that side, YouTube-style.
  void _accumSeek(int dir) {
    HapticFeedback.lightImpact(); // tactile tick on each seek tap
    if (_seekSide != dir) {
      // Direction flipped mid-burst: commit whatever was pending the old way
      // first, then start a fresh count on the new side.
      _flushPendingSeek();
      _seekAccum = 0;
    }
    _seekSide = dir;
    _seekAccum += _seekSeconds;
    _pendingSeek += dir * _seekSeconds;
    _seekTick++; // re-key the indicator so its slide/fade replays each tap
    _seekLabelTimer?.cancel();
    setState(() {}); // the indicator updates instantly for immediate feedback
    // Debounce the real jump: only seek once tapping settles, so rapid taps are
    // one smooth jump instead of a re-buffer per tap.
    _seekDebounceTimer?.cancel();
    _seekDebounceTimer = Timer(
      const Duration(milliseconds: 350),
      _flushPendingSeek,
    );
    _seekLabelTimer = Timer(const Duration(milliseconds: 800), () {
      if (mounted) {
        setState(() {
          _seekSide = 0;
          _seekAccum = 0;
        });
      }
    });
    // Don't pop the full controls on a double-tap seek — show only the seek
    // indicator so the video/subtitles stay unobstructed (YouTube-style). Keep
    // the controls alive only if they were already showing.
    if (_controlsVisible) _scheduleHide();
  }

  /// Apply the accumulated (debounced) double-tap seek as a single jump.
  void _flushPendingSeek() {
    _seekDebounceTimer?.cancel();
    if (_pendingSeek != 0) {
      _c.seekBy(Duration(seconds: _pendingSeek));
      _pendingSeek = 0;
    }
  }

  // ── Gestures ────────────────────────────────────────────────────────────

  /// Double-tap a side zone to seek. dir −1 = left/rewind, +1 = right/forward.
  void _seekZone(int dir) => _accumSeek(dir);

  /// Height of the strip left to the system at the top of the player, so a
  /// pull-down there opens the notification shade rather than dragging
  /// brightness or volume.
  static const double _kEdgeBand = 48;

  /// The same at the bottom, asked of the device rather than guessed: the home
  /// bar is a different height across phones, and in landscape it is not where
  /// a portrait guess would put it. Floored so a device reporting nothing
  /// still leaves a band.
  double _bottomBand(BuildContext context) {
    final system = MediaQuery.systemGestureInsetsOf(context).bottom;
    return system > 24 ? system : 24;
  }

  // The center of landscape video is reserved for returning to the watch page.
  // The sides adjust brightness and volume. Each drag seeds from the current value, then
  // tracks finger movement; a swipe across ~70% of the height covers 0→100%.
  void _onVDragDown(DragDownDetails d) {
    final width = MediaQuery.sizeOf(context).width;
    final x = d.localPosition.dx;
    if (_watchPageEnabled &&
        MediaQuery.orientationOf(context) == Orientation.landscape &&
        x >= width / 3 &&
        x <= width * 2 / 3) {
      _fullscreenExitStartY = _pinching ? double.infinity : d.globalPosition.dy;
    } else {
      _fullscreenExitStartY = null;
    }
  }

  Future<void> _onVDragStart(DragStartDetails d) async {
    if (_fullscreenExitStartY != null || !_gesturesEnabled) return;
    _lastHudPct = -1; // fresh swipe → don't tick on the first sample
    _dragIsBrightness =
        d.localPosition.dx < MediaQuery.of(context).size.width / 2;
    if (_dragIsBrightness) {
      try {
        _dragValue = await ScreenBrightness.instance.application;
      } catch (_) {
        _dragValue = 0.5;
      }
    } else {
      // CloudStream-style: the 0–200% slider maps 0–100% to the REAL system
      // volume and 100–200% to mpv's software boost. Seed from whichever is
      // active so the drag continues from the current level (1.0 = 200%).
      final boost =
          sl<PlaybackPrefs>().volumeBoost; // 100..200 (100 = no boost)
      final double combined = boost > 100
          ? boost /
                100.0 // boosted → 1..2
          : (await FlutterVolumeController.getVolume()) ?? 0.5; // system → 0..1
      _dragValue = (combined / 2).clamp(0.0, 1.0);
    }
  }

  void _onVDragUpdate(DragUpdateDetails d) {
    final start = _fullscreenExitStartY;
    if (start != null) {
      final distance = d.globalPosition.dy - start;
      _fullscreenRotationPull.value = distance > 0 ? distance : 0;
      return;
    }
    if (!_gesturesEnabled || _pinching) return;
    final h = MediaQuery.of(context).size.height;
    // Drag up (negative delta) increases the value.
    _dragValue = (_dragValue - d.primaryDelta! / (h * 0.7)).clamp(0.0, 1.0);
    if (_dragIsBrightness) {
      ScreenBrightness.instance
          .setApplicationScreenBrightness(_dragValue)
          .catchError((_) {});
    } else {
      // 0–200% slider: 0–100% drives the REAL system volume; >100% pins the
      // system at max and adds mpv's software gain (CloudStream's model).
      final combined = (_dragValue * 2).clamp(0.0, 2.0); // 0..2
      FlutterVolumeController.setVolume(combined.clamp(0.0, 1.0));
      final boost = combined <= 1.0 ? 100 : (combined * 100).round();
      if (boost != sl<PlaybackPrefs>().volumeBoost) _c.setVolumeBoost(boost);
    }
    // Haptic tick when the value crosses a landmark (min / system-max / boost).
    final pct = ((_dragIsBrightness ? 1 : 2) * _dragValue * 100).round();
    if (_lastHudPct >= 0) {
      for (final b
          in (_dragIsBrightness ? const [0, 100] : const [0, 100, 200])) {
        if ((_lastHudPct - b) * (pct - b) <= 0 && _lastHudPct != pct) {
          HapticFeedback.selectionClick();
          break;
        }
      }
    }
    _lastHudPct = pct;
    setState(() {
      _hudVisible = true;
      _hudValue = _dragValue;
      _hudIsBrightness = _dragIsBrightness;
    });
  }

  void _onVDragEnd(DragEndDetails d) {
    final start = _fullscreenExitStartY;
    _fullscreenExitStartY = null;
    _fullscreenRotationPull.value = 0;
    if (start != null) {
      if (d.globalPosition.dy - start >= watchPageRotationSwipeDistance) {
        _enterWatchPage();
      }
      return;
    }
    if (!_gesturesEnabled) return;
    _hudTimer?.cancel();
    _hudTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted) setState(() => _hudVisible = false);
    });
  }

  // Horizontal swipe across the surface scrubs the position; a time bubble shows
  // the target while dragging, and the seek commits on release.
  void _onHDragStart(DragStartDetails d) {
    if (!_swipeSeekEnabled) return;
    if (_duration <= Duration.zero) return; // can't scrub without a duration
    _hSeekStart = _c.player.state.position;
    _hSeekTarget = _hSeekStart;
    setState(() => _hSeeking = true);
  }

  void _onHDragUpdate(DragUpdateDetails d) {
    if (!_hSeeking || _pinching) return;
    final w = MediaQuery.of(context).size.width;
    // Map the full screen width to the whole duration, so a partial swipe can
    // reach anywhere (e.g. 7s → 20min) — like scrubbing the whole bar.
    final perPx = _duration.inMilliseconds / w;
    final deltaMs = (d.primaryDelta! * perPx).round();
    var t = _hSeekTarget.inMilliseconds + deltaMs;
    t = t.clamp(0, _duration.inMilliseconds);
    setState(() => _hSeekTarget = Duration(milliseconds: t));
  }

  void _onHDragEnd(DragEndDetails d) {
    if (!_hSeeking) return;
    _c.seekTo(_hSeekTarget);
    setState(() => _hSeeking = false);
    _bumpControls();
  }

  // ── Pinch-to-zoom — raw-pointer driven so it never fights the 1-finger
  // gestures above. Two fingers down → start; their spread sets the zoom and
  // their midpoint pans; releasing a finger ends it (snapping back to fit when
  // near 1×). The video is scaled by [_zoom]/[_zoomPan] in build(). ──────────
  void _onPointerDown(PointerDownEvent e) {
    if (Platform.isWindows) return;
    _pointers[e.pointer] = e.position;
    if (_pointers.length > 1 && _fullscreenExitStartY != null) {
      _fullscreenExitStartY = double.infinity;
      _fullscreenRotationPull.value = 0;
    }
    if (_pointers.length == 2 && !_locked) _startPinch();
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (!_pointers.containsKey(e.pointer)) return;
    _pointers[e.pointer] = e.position;
    if (_pinching && _pointers.length >= 2) _updatePinch();
  }

  void _onPointerUp(PointerEvent e) {
    _pointers.remove(e.pointer);
    if (_pointers.length < 2 && _pinching) _endPinch();
  }

  void _startPinch() {
    final p = _pointers.values.toList();
    _pinchBaseDist = (p[0] - p[1]).distance;
    _pinchBaseFocal = Offset((p[0].dx + p[1].dx) / 2, (p[0].dy + p[1].dy) / 2);
    _pinchBaseZoom = _zoom;
    _pinchBasePan = _zoomPan;
    setState(() {
      _pinching = true;
      _hSeeking = false; // cancel any 1-finger scrub the first finger started
      _hudVisible = false; // and any brightness/volume HUD
    });
  }

  void _updatePinch() {
    if (_pinchBaseDist <= 0) return;
    final p = _pointers.values.toList();
    final dist = (p[0] - p[1]).distance;
    final focal = Offset((p[0].dx + p[1].dx) / 2, (p[0].dy + p[1].dy) / 2);
    final z = (_pinchBaseZoom * dist / _pinchBaseDist).clamp(1.0, 4.0);
    setState(() {
      _zoom = z;
      _zoomPan = _clampPan(_pinchBasePan + (focal - _pinchBaseFocal), z);
    });
  }

  void _endPinch() {
    setState(() {
      _pinching = false;
      if (_zoom < 1.08) {
        // pinched back near fit → snap cleanly to 1× and recentre
        _zoom = 1.0;
        _zoomPan = Offset.zero;
      }
    });
  }

  /// Keep the panned, zoomed video from sliding past its own edges.
  Offset _clampPan(Offset pan, double zoom) {
    final size = MediaQuery.of(context).size;
    final maxX = (zoom - 1) * size.width / 2;
    final maxY = (zoom - 1) * size.height / 2;
    return Offset(
      pan.dx.clamp(-maxX, maxX).toDouble(),
      pan.dy.clamp(-maxY, maxY).toDouble(),
    );
  }

  // ── Lock / zoom / up-next ─────────────────────────────────────────────────

  /// The user's control arrangement, re-read each build so a change made in
  /// Settings is live the moment you come back to the player.
  PlayerControlsConfig get _barConfig {
    final p = sl<PlaybackPrefs>();
    return PlayerControlsConfig(
      top: p.playerBarTop ?? PlayerControlsConfig.defaultTop,
      left: p.playerBarLeft ?? PlayerControlsConfig.defaultLeft,
      right: p.playerBarRight ?? PlayerControlsConfig.defaultRight,
      // Windows drops Cast / PiP, which never render there.
    ).sanitised(unavailable: unavailablePlayerControls());
  }

  /// Settings, from the top bar. Pushed over the player rather than replacing
  /// it, so the session, position and resolved source survive — coming back
  /// picks up exactly where it left off.
  ///
  /// Playback is paused on the way in: the video is hidden behind the route,
  /// and audio carrying on under a settings list reads as a bug. It resumes
  /// on return only if it was actually playing when you left.
  Future<void> _openSettings() async {
    final previousSpeed = sl<PlaybackPrefs>().defaultSpeed;
    final previousSubtitle = sl<PlaybackPrefs>().subtitlePreference;
    final wasPlaying = _c.player.state.playing;
    if (wasPlaying) _c.togglePlay();
    // Settings is built for portrait, but the player pins landscape and hides
    // the system bars — leaving that in place renders it sideways with no
    // status bar. Hand both back for the trip, then take them again on return.
    await SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (!mounted) return;
    // Windows: Esc leaves Settings, and Settings knows it returns to the
    // player. Phone pushes the plain screen as before.
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (settingsContext) => _windowsDesktopUi
            ? CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.escape): () =>
                      Navigator.of(settingsContext).maybePop(),
                },
                child: const Focus(
                  autofocus: true,
                  child: SettingsScreen(returnToPlayer: true),
                ),
              )
            : const SettingsScreen(),
      ),
    );
    if (!mounted) return;
    // Back to whichever orientation you were watching in — not landscape by
    // default, or a portrait session would end up sideways after a settings trip.
    await SystemChrome.setPreferredOrientations(_orientationLock);
    _applyPlayerSystemUi();
    // Windows: apply what changed in Settings to the still-open player.
    if (_windowsDesktopUi) {
      await _c.applySavedPlaybackSettings();
      if (!mounted) return;
      // A language changed in app settings must reach the still-open episode;
      // normal track restoration runs once per episode and will not retry
      // itself.
      if (sl<PlaybackPrefs>().subtitlePreference != previousSubtitle) {
        _c.reapplyPreferredSubtitle();
      }
      if (sl<PlaybackPrefs>().defaultSpeed != previousSpeed) {
        _c.setRate(sl<PlaybackPrefs>().defaultSpeed);
      }
      _syncWakelock();
    }
    if (!mounted) return;
    if (wasPlaying && !_c.player.state.playing) _c.togglePlay();
    // Windows: re-read controls, gesture and skip preferences on return.
    if (_windowsDesktopUi) setState(() {});
    _bumpControls();
  }

  void _toggleLock() {
    setState(() {
      _locked = !_locked;
      if (_locked) {
        _controlsVisible = false;
      } else {
        _controlsVisible = true;
        _scheduleHide();
      }
    });
  }

  void _cycleFit() {
    setState(() => _fitIndex = (_fitIndex + 1) % _fits.length);
    _bumpControls(); // the top-bar zoom label reflects the new mode
  }

  /// A manual skip action for the detected segment at [pos].
  Widget? _skipButtonFor(Duration pos, {required bool controlsVisible}) {
    if (!_skipIntroEnabled) return null;
    for (final iv in _c.currentSkips) {
      // Hide a beat before the interval ends so it doesn't flicker at the edge.
      if (pos >= iv.start && pos < iv.end - const Duration(seconds: 1)) {
        // Windows keeps its own bordered pill that stays up for the whole
        // interval. Only a recap is named; an opening/ending keeps the plain
        // "Skip" it has always had. [controlsVisible] is not used here.
        if (_windowsDesktopUi) {
          return _SkipButton(
            key: ValueKey((_c.state.currentIndex, iv.start, iv.type)),
            label: isRecapSkip(iv.type) ? 'Skip Recap' : 'Skip',
            onTap: () {
              _c.seekTo(iv.end);
              _bumpControls();
            },
          );
        }
        return PlayerSegmentSkipButton(
          key: ValueKey((_c.state.currentIndex, iv.start, iv.type)),
          label: skipLabel(iv.type),
          controlsVisible: controlsVisible,
          onTap: () {
            _c.seekTo(iv.end);
            _bumpControls();
          },
        );
      }
    }
    return null;
  }

  /// MegaSkip: jump forward by the configured seconds (clamped to the end) and
  /// flash a brief "+Ns" indicator (Aniyomi-style). Independent of the accurate
  /// AniSkip OP/ED skip above.
  void _megaSkip() {
    _c.seekBy(Duration(seconds: _megaSkipSeconds));
    _bumpControls();
    _megaFlashTimer?.cancel();
    setState(() => _megaFlash = true);
    _megaFlashTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _megaFlash = false);
    });
  }

  Future<void> _captureScreenshot() async {
    // Instant camera-flash feedback. It's a Flutter overlay (not in the mpv
    // frame), so it never corrupts the captured image.
    setState(() => _flashing = true);
    Future.delayed(const Duration(milliseconds: 130), () {
      if (mounted) setState(() => _flashing = false);
    });
    if (Platform.isWindows) {
      await _captureScreenshotWindows();
    } else {
      await _c.captureScreenshot(); // saves to gallery + toasts the result
    }
    _bumpControls();
  }

  /// Windows: gal writes into the Pictures library with no file path to show
  /// and "gallery" wording, so the PNG goes to Pictures\Zangetsu here and the
  /// notice offers Show in folder.
  Future<void> _captureScreenshotWindows() async {
    try {
      final bytes = await _c.player.screenshot(format: 'image/png');
      if (bytes == null || bytes.isEmpty) {
        if (mounted) showAppToast(context, "Couldn't capture the frame");
        return;
      }
      final file = await saveWindowsSnapshot(
        bytes,
        picturesDir: await windowsPicturesDirectory(),
      );
      if (mounted) showSnapshotSavedNotice(context, file.path);
    } catch (e) {
      AppLogger.instance.log('[snapshot] save failed: $e');
      if (mounted) showAppToast(context, 'Screenshot failed');
    }
  }

  void _onEpisodeComplete() {
    // Sleep timer set to "end of episode" — stop here instead of advancing.
    if (_sleepEndOfEpisode) {
      _c.player.pause();
      setState(() {
        _sleepActive = false;
        _sleepEndOfEpisode = false;
      });
      if (_sleepCloseApp) SystemNavigator.pop(); // exit the app
      return;
    }
    if (!_c.hasPlayableNext) return;
    if (!sl<PlaybackPrefs>().autoplayNext) return;
    _upNextTimer?.cancel();
    setState(() {
      _upNext = true;
      _upNextLeft = 5;
      _controlsVisible = false;
    });
    _upNextTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return;
      setState(() => _upNextLeft -= 1);
      if (_upNextLeft <= 0) {
        t.cancel();
        _playUpNext();
      }
    });
  }

  void _playUpNext() {
    _upNextTimer?.cancel();
    setState(() => _upNext = false);
    _c.playNext(auto: true); // binge / Next both honour "Auto-skip filler"
  }

  void _dismissUpNext() {
    _upNextTimer?.cancel();
    setState(() => _upNext = false);
  }

  // ── Anime4K enhancement (real-time GLSL upscaler) ─────────────────────────
  void _openEnhanceSheet() {
    // Shaders are downloaded on demand from Settings; if they aren't on disk
    // yet, point the user there instead of showing an inert list.
    if (!ShaderPresets.downloaded) {
      _sheet<void>(
        _SheetColumn(
          header: context.l10n.anime4kEnhancement,
          children: [
            _SheetRow(
              label: context.l10n.downloadInSettings,
              subtitle: context.l10n.getTheAnime4KShaders06MBThenTurnItOn,
              active: false,
              onTap: () => Navigator.pop(context),
            ),
          ],
        ),
      );
      return;
    }
    final prefs = sl<PlaybackPrefs>();
    final currentStyle = prefs.videoShaderStyle;
    final currentTier = prefs.videoShaderTier;
    _sheet<void>(
      _SheetColumn(
        header: context.l10n.anime4kEnhancement,
        children: [
          for (final s in ShaderPresets.styles)
            _SheetRow(
              label: s.label,
              subtitle: s.description,
              active: s.id == currentStyle,
              onTap: () {
                Navigator.pop(context);
                _c.setShaderStyle(s.id);
                if (mounted) setState(() {}); // refresh the More icon state
                _bumpControls();
              },
            ),
          // GPU tier — how heavy the upscaler runs. Shown with what each does.
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Text(
              context.l10n.gpuTIER,
              style: AppText.caption.copyWith(
                color: AppColors.textTertiary,
                letterSpacing: 1.2,
              ),
            ),
          ),
          for (final t in ShaderPresets.tiers)
            _SheetRow(
              label: ShaderPresets.tierLabel(t),
              subtitle: ShaderPresets.tierDescription(t),
              active: t == currentTier,
              onTap: () {
                Navigator.pop(context);
                _c.setShaderTier(t);
                if (mounted) setState(() {});
                _bumpControls();
              },
            ),
        ],
      ),
    );
  }

  // ── Colour adjustment (mpv equalizer sliders + quick presets) ─────────────
  void _openColorProfileSheet() {
    _sheet<void>(_ColorSheet(controller: _c, onInteract: _bumpControls));
  }

  // ── Episodes picker — slides in from the right (CloudStream-style) ─────────
  void _openEpisodesPanel() {
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Episodes',
      // Windows keeps the same light scrim as the other docked panels.
      barrierColor: playerMenusDocked ? Colors.black26 : Colors.black54,
      transitionDuration: const Duration(milliseconds: 240),
      pageBuilder: (ctx, _, _) {
        final panel = Align(
          alignment: AlignmentDirectional.centerEnd,
          child: _EpisodesPanel(
            episodes: _c.episodes,
            currentIndex: _c.state.currentIndex,
            cover: widget.cover,
            coverHeaders: widget.coverHeaders,
            fillerEps: _c.fillerEpisodes.value,
            onSelect: (i) {
              Navigator.pop(ctx);
              if (i != _c.state.currentIndex) _c.openEpisode(i);
              _bumpControls();
            },
          ),
        );
        // Windows: Esc closes the panel itself, ahead of the window-level Esc
        // (leave fullscreen / go back), like the other docked panels.
        return playerMenusDocked ? _EscCloses(child: panel) : panel;
      },
      transitionBuilder: (ctx, anim, _, child) => SlideTransition(
        position: Tween(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(CurvedAnimation(parent: anim, curve: Curves.easeOutCubic)),
        child: child,
      ),
    );
  }

  // ── Sleep timer ───────────────────────────────────────────────────────────
  void _openSleepSheet() {
    void choose(Duration? d, {bool endOfEpisode = false}) {
      Navigator.pop(context);
      _setSleep(d, endOfEpisode: endOfEpisode);
    }

    _sheet<void>(
      StatefulBuilder(
        builder: (context, setSheet) => _SheetColumn(
          header: context.l10n.sleepTimer,
          children: [
            _SheetRow(
              label: context.l10n.off,
              active: !_sleepActive,
              onTap: () => choose(null),
            ),
            for (final m in const [5, 15, 30, 45, 60])
              _SheetRow(
                label: context.l10n.timerMinutes(m),
                active: false,
                onTap: () => choose(Duration(minutes: m)),
              ),
            _SheetRow(
              label: context.l10n.endOfEpisode,
              active: _sleepEndOfEpisode,
              onTap: () => choose(null, endOfEpisode: true),
            ),
            _SheetRow(
              label: context.l10n.closeAppWhenTimerEnds,
              subtitle: context.l10n.exitTheAppToSaveBattery,
              active: false,
              toggleValue: _sleepCloseApp,
              onTap: () => setSheet(() => _sleepCloseApp = !_sleepCloseApp),
            ),
          ],
        ),
      ),
    );
  }

  void _setSleep(Duration? d, {bool endOfEpisode = false}) {
    _sleepTimer?.cancel();
    setState(() {
      _sleepEndOfEpisode = endOfEpisode;
      _sleepActive = endOfEpisode || d != null;
    });
    if (d != null) {
      _sleepTimer = Timer(d, () {
        if (!mounted) return;
        _c.player.pause();
        setState(() => _sleepActive = false);
        if (_sleepCloseApp) SystemNavigator.pop(); // exit the app
      });
    }
    // Confirm what was armed — otherwise there's no sign the timer is on.
    final msg = endOfEpisode
        ? 'Sleep timer: end of this episode'
        : d != null
        ? 'Sleep timer set for ${d.inMinutes} min'
              '${_sleepCloseApp ? ' · closes the app' : ''}'
        : 'Sleep timer off';
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
      );
    _bumpControls();
  }

  static String _fmtDur(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$m:$s' : '$m:$s';
  }

  /// The one stable video surface: the live texture plus the poster that
  /// covers it until the first frame decodes. Shared by fullscreen and the
  /// portrait watch page — the [Video] widget re-attaches to the same
  /// controller, so switching layouts never re-opens the stream.
  /// The video picture itself.
  Widget _videoView() => Video(
    controller: _c.videoController,
    controls: NoVideoControls,
    fit: _fits[_fitIndex].$1,
    // Windows: media_kit renders each frame at the video's own size and
    // Flutter stretches it to the window, so this sampling IS the scaler
    // (mpv's own scale setting never runs). media_kit's default (low = plain
    // bilinear) made a 720p / 480p episode look soft and smeared on a bigger
    // window; high uses a bicubic filter. A video above 1440p goes back to
    // bilinear (see [videoFilterQuality]). Phone keeps media_kit's default.
    filterQuality: videoFilterQuality(
      windows: _windowsDesktopUi,
      videoWidth: _c.player.state.width,
      videoHeight: _c.player.state.height,
    ),
    subtitleViewConfiguration: const SubtitleViewConfiguration(visible: false),
  );

  Widget _buildVideoSurface() {
    return Stack(
      fit: StackFit.expand,
      children: [
        // The video. NoVideoControls disables media_kit's built-in
        // controls (which include their own buffering spinner + gestures)
        // so only our custom controls show — fixes the duplicate
        // spinner / double controls.
        Center(
          child: ValueListenableBuilder<int>(
            valueListenable: _c.subtitleStyleRev,
            builder: (context, _, _) => Transform.translate(
              // Pinch-zoom: scale about centre, then pan. Overflow is
              // clipped by the Stack so a zoomed frame crops to screen.
              offset: _zoomPan,
              child: Transform.scale(
                scale: _zoom,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // Windows: rebuilt when the video size arrives, so a 4K
                    // film can switch to the cheaper filter (see
                    // [videoFilterQuality]). Phone builds the Video directly
                    // as before.
                    if (_windowsDesktopUi)
                      StreamBuilder<int?>(
                        stream: _c.player.stream.height,
                        initialData: _c.player.state.height,
                        builder: (context, _) => _videoView(),
                      )
                    else
                      _videoView(),
                    if (!_c.styledSubtitlesOn)
                      StreamBuilder<List<String>>(
                        stream: _c.player.stream.subtitle,
                        initialData: _c.player.state.subtitle,
                        builder: (context, snapshot) {
                          final prefs = sl<PlaybackPrefs>();
                          return PositionedSubtitle(
                            text: (snapshot.data ?? const <String>[])
                                .where((line) => line.trim().isNotEmpty)
                                .join('\n'),
                            position: prefs.subtitlePosition,
                            style: buildSubtitleTextStyle(
                              prefs,
                              fontSize: 32 * prefs.subtitleScale,
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),

        Positioned.fill(
          child: StreamBuilder<int?>(
            stream: _c.player.stream.width,
            initialData: _c.player.state.width,
            builder: (context, snap) {
              if (_windowsDesktopUi) {
                // Windows poster-on-start: the episode's poster covers the
                // black surface until the first frame decodes, then fades
                // out. No text: the watch page draws its own spinner.
                final hasFrame = (snap.data ?? 0) > 0;
                final img =
                    (_c.currentEpisode.thumbnail?.trim().isNotEmpty ?? false)
                    ? _c.currentEpisode.thumbnail!.trim()
                    : (widget.cover ?? '');
                return IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: hasFrame || img.isEmpty ? 0 : 1,
                    duration: const Duration(milliseconds: 350),
                    child: img.isEmpty
                        ? const ColoredBox(color: Colors.black)
                        : Stack(
                            fit: StackFit.expand,
                            children: [
                              CachedNetworkImage(
                                imageUrl: img,
                                httpHeaders: widget.coverHeaders,
                                fit: BoxFit.cover,
                                errorWidget: (c, u, e) =>
                                    const ColoredBox(color: Colors.black),
                              ),
                              // subtle scrim so it reads as a player background
                              const DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Color(0x33000000),
                                ),
                              ),
                            ],
                          ),
                  ),
                );
              }
              if ((snap.data ?? 0) > 0) return const SizedBox.shrink();
              return IgnorePointer(
                child: _loadingBackdropBody(
                  _c.state.torrentPhase ??
                      (_c.state.loadingSources
                          ? 'Finding streams…'
                          : 'Starting playback…'),
                  thumb: _c.currentEpisode.thumbnail,
                ),
              );
            },
          ),
        ),
        if (_guide.isNotEmpty)
          // Lines up with the back arrow (32 margin + 12 icon padding). Sits
          // under the title block while the controls are up, and floats to the
          // corner once they hide.
          AnimatedPositioned(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            // Portrait card: the surface already starts below the status bar and
            // its back button is a 32px circle at 6 (arrow glyph at 13), so use
            // card-relative offsets there.
            top:
                _watchPageEnabled &&
                    _presentation == PlayerPresentation.watchPage
                ? (_controlsVisible ? 46 : 12)
                : MediaQuery.paddingOf(context).top +
                      (_controlsVisible ? 68 : 24),
            left:
                _watchPageEnabled &&
                    _presentation == PlayerPresentation.watchPage
                ? 13
                : 44,
            child: IgnorePointer(
              child: ParentalGuideCard(
                key: ValueKey(_guideKey),
                warnings: _guide,
                onDone: () {
                  if (mounted) setState(() => _guide = const []);
                },
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildUpNextCard() {
    final nextIdx = _c.state.currentIndex + 1;
    final next = nextIdx < _c.episodes.length ? _c.episodes[nextIdx] : null;
    final epNum = next?.number?.toInt() ?? (nextIdx + 1);
    final name = next?.title.trim() ?? '';
    final hasName = name.isNotEmpty && name.toLowerCase() != 'episode $epNum';
    // Thumbnail for the up-next episode (falls back to the show cover).
    final img = (next?.thumbnail?.trim().isNotEmpty ?? false)
        ? next!.thumbnail!.trim()
        : (widget.cover ?? '');
    return Align(
      alignment: const Alignment(0.95, 0.7),
      child: Container(
        width: 260,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.82),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.hairline, width: 0.5),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (img.isNotEmpty) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: CachedNetworkImage(
                    imageUrl: img,
                    httpHeaders: widget.coverHeaders,
                    fit: BoxFit.cover,
                    errorWidget: (_, _, _) => Container(color: Colors.white10),
                  ),
                ),
              ),
              const SizedBox(height: 10),
            ],
            Text(
              'Up next in $_upNextLeft',
              style: AppText.caption.copyWith(color: Colors.white70),
            ),
            const SizedBox(height: 4),
            Text(
              hasName ? 'E$epNum · $name' : 'Episode $epNum',
              style: AppText.headline.copyWith(color: Colors.white),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: _playUpNext,
                    child: Container(
                      height: 38,
                      decoration: BoxDecoration(
                        color: AppColors.accent,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      alignment: Alignment.center,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 20,
                          ),
                          SizedBox(width: 4),
                          Text(
                            'Play now',
                            style: TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Semantics(
                  button: true,
                  label: context.l10n.dismiss,
                  child: GestureDetector(
                    onTap: _dismissUpNext,
                    child: Container(
                      height: 38,
                      width: 38,
                      decoration: BoxDecoration(
                        color: AppColors.surface2,
                        borderRadius: BorderRadius.circular(9),
                      ),
                      alignment: Alignment.center,
                      child: const Icon(
                        Icons.close_rounded,
                        color: Colors.white,
                        size: 20,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // Compact "Next Episode" pill shown bottom-right during the last ~75s, so the
  // user can advance manually before the auto "Up next" card kicks in. This is a
  // manual action, so it ignores the autoplayNext pref.
  Widget _buildOutroNextButton() {
    if (!_c.hasPlayableNext) return const SizedBox.shrink();
    return StreamBuilder<Duration>(
      stream: _positionBySecond,
      builder: (context, snap) {
        final pos = snap.data ?? Duration.zero;
        final dur = _c.player.state.duration;
        final remaining = dur - pos;
        final show =
            dur > Duration.zero && remaining <= const Duration(seconds: 75);
        if (!show) return const SizedBox.shrink();
        return Positioned(
          bottom: 16,
          right: 16,
          child: GestureDetector(
            onTap: _playUpNext,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.hairline, width: 0.5),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.skip_next, color: Colors.white, size: 20),
                  SizedBox(width: 6),
                  Text(
                    'Next Episode',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  // ── Portrait watch page ────────────────────────────────────────────────

  /// Key of the show the lazy description fetch was requested for. Entries
  /// without a detail snapshot enrich once per show, lazily, and never delay
  /// playback: a new show (or a changed key) re-arms, anything else reuses.
  String? _descKey;
  String? _enrichedDescription;

  /// Show synopsis for entries that arrived without one (anything but Details
  /// and offline downloads). Fire-and-forget with arrival guards: a changed
  /// show, a disposed screen, or a failed fetch just leaves the section
  /// hidden — the title and episodes were already on screen.
  void _maybeEnrichDescription() {
    if (widget.localOnly) return;
    final url = widget.showUrl?.trim() ?? '';
    if (url.isEmpty) return;
    if ((widget.showDescription?.trim().isNotEmpty ?? false)) return;
    final key = '${widget.sourceId}::$url';
    if (_descKey == key) return;
    _descKey = key;
    final requestedKey = key;
    unawaited(
      sl<CatalogueRepository>()
          .detail(url, sourceId: widget.sourceId)
          .then((d) {
            if (!mounted || _descKey != requestedKey) return;
            final desc = d.description?.trim() ?? '';
            if (desc.isEmpty || _enrichedDescription == desc) return;
            setState(() => _enrichedDescription = desc);
          })
          .catchError((_) {}),
    );
  }

  /// The autoplay target under the same rule the Next button and autoplay use
  /// (auto-skip filler when that pref is on). Null = no next episode.
  int? _upNextIndex() => nextAutoplayIndex(
    currentIndex: _c.state.currentIndex,
    episodes: _c.episodes,
    fillerEps: _c.fillerEpisodes.value,
    autoSkipFiller: sl<PlaybackPrefs>().autoSkipFiller,
  );

  void _openComingSoonSheet() {
    // Windows panel: the shared title row with a close button, no inner card.
    if (playerMenusDocked) {
      _sheet<void>(
        Builder(
          builder: (ctx) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PanelTitleBar(title: ctx.l10n.watchComments),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                child: Text(
                  ctx.l10n.watchComingSoon,
                  style: AppText.body.copyWith(color: AppColors.textSecondary),
                ),
              ),
            ],
          ),
        ),
      );
      return;
    }
    _sheet<void>(
      _SheetSurface(
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.chat_bubble_outline_rounded,
                  color: AppColors.accent,
                  size: 28,
                ),
                const SizedBox(height: 12),
                Text(
                  context.l10n.watchComments,
                  style: AppText.title.copyWith(color: Colors.white),
                ),
                const SizedBox(height: 6),
                Text(
                  context.l10n.watchComingSoon,
                  style: AppText.body.copyWith(color: AppColors.textSecondary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _setAutoplayNext(bool value) async {
    await sl<PlaybackPrefs>().setAutoplayNext(value);
    if (mounted) setState(() {});
  }

  void _openWatchMorePanel() {
    _ControlsOverlay.showPlayerMorePanel(
      context: context,
      animatePortraitEntrance: true,
      onInteract: _bumpControls,
      decoderLabel: _shortDecoder(_c.decoderMode),
      enhanceActive: sl<PlaybackPrefs>().videoShaderStyle != 'off',
      onDecoder: _openDecoderSheet,
      onEnhance: _openEnhanceSheet,
      onColorProfile: _openColorProfileSheet,
      onScreenshot: _captureScreenshot,
      sleepActive: _sleepActive,
      onSleep: _openSleepSheet,
      onMinimize: _minimizeAction,
      onPip: _pipSupported
          ? _enterPip
          // Windows: the PiP control / More row opens the mini player.
          : (_windowsDesktopUi ? _popOutToFloatingPlayer : null),
      onSwitchPlayer: _canSwitchToNative ? _switchToNativePlayer : null,
      ambientActive: sl<PlaybackPrefs>().ambientPlayer,
      onAmbientToggle: _toggleAmbientPlayer,
      // Windows: the stream link for the Copy / external player rows.
      controller: _c,
    );
  }

  /// Flips the "Ambient player screen" setting from the player's own More
  /// sheet — same pref both engines read, so Settings stays in sync too.
  Future<void> _toggleAmbientPlayer() async {
    final next = !sl<PlaybackPrefs>().ambientPlayer;
    await sl<PlaybackPrefs>().setAmbientPlayer(next);
    if (next) {
      _startAmbientSampler();
    } else {
      _stopAmbientSampler();
    }
    if (mounted) setState(() {});
  }

  /// Portrait watch page: the stable surface on top, episode info below.
  /// Rebuilt from cubit state, so episode changes refresh the header and
  /// Up-next — but position ticks never reach here (they stay inside the
  /// seek row's own StreamBuilders).
  bool _watchEpisodeWatched(int index) =>
      index >= 0 &&
      index < _c.episodes.length &&
      (widget.resume
              .get(
                widget.sourceId,
                widget.showUrl ?? widget.sourceId,
                _c.episodes[index].id,
              )
              ?.finished ??
          false);

  Future<void> _setWatchEpisodeWatched(int index, bool watched) async {
    if (index < 0 || index >= _c.episodes.length) return;
    final ep = _c.episodes[index];
    try {
      await widget.resume.setWatched(
        widget.sourceId,
        widget.showUrl ?? widget.sourceId,
        ep.id,
        watched: watched,
      );
      if (!mounted) return;
      setState(() {});
      showAppToast(
        context,
        watched ? context.l10n.markedAsWatched : context.l10n.markedUnwatched,
      );
      if (watched) {
        unawaited(
          phoneScrobbleOnLaunch(
            episode: ep,
            episodes: _c.episodes,
            malId: widget.malId,
            scrobbleTitle: widget.scrobbleTitle ?? widget.showTitle,
            tmdbId: widget.tmdbId,
            tmdbIsTv: widget.tmdbIsTv,
            imdbId: widget.imdbId,
            auto: false,
          ),
        );
      }
    } catch (_) {
      if (mounted) showAppToast(context, 'Could not update watched status');
    }
  }

  Future<void> _playWatchEpisodeMirror(int index) async {
    if (index < 0 || index >= _c.episodes.length || _c.isClosed) return;
    final ep = _c.episodes[index];
    final playingIndex = _c.state.currentIndex;
    // Stremio titles keep their own links sheet on phone/TV. Windows keeps
    // its full resolve and the generic Play mirror panel.
    if (!_windowsDesktopUi &&
        widget.sourceId == stremioSourceId &&
        StremioRef.isRef(ep.url) &&
        sl.isRegistered<StremioManager>()) {
      final manager = sl<StremioManager>();
      final ref = StremioRef.parse(ep.url);
      if (!manager.canOpen(ref)) return;
      final stremioPick = await showStremioEpisodeLinksSheet(
        context,
        manager: manager,
        ref: ref,
        title: ep.title.isEmpty ? (widget.showTitle ?? '') : ep.title,
      );
      if (stremioPick == null ||
          !mounted ||
          _c.isClosed ||
          _c.state.currentIndex != playingIndex) {
        return;
      }
      await _applyMirrorPick(index, ep, stremioPick);
      return;
    }
    final url = _c.categories.length > 1
        ? tvEpisodeUrl(ep.url, _c.activeCategory)
        : ep.url;
    final navigator = Navigator.of(context, rootNavigator: true);
    final loading = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    var done = false;
    var canceled = false;
    unawaited(
      navigator.push(loading).then((_) {
        if (!done) canceled = true;
      }),
    );
    List<VideoSource> sources;
    try {
      sources = sl.isRegistered<CatalogueRepository>()
          ? await sl<CatalogueRepository>().sources(
              url,
              sourceId: widget.sourceId,
              fast: false,
            )
          : await widget.resolveSources(url);
    } catch (_) {
      sources = const [];
    } finally {
      if (!loading.isActive) canceled = true;
      done = true;
      if (loading.isActive) navigator.removeRoute(loading);
    }
    if (!mounted ||
        canceled ||
        _c.isClosed ||
        _c.state.currentIndex != playingIndex) {
      return;
    }
    if (sources.isEmpty) {
      showAppToast(context, context.l10n.noSourcesFoundForThisEpisode);
      return;
    }
    final picked = await showMirrorSheet(
      context,
      episodeLabel: ep.title,
      sources: sources,
    );
    if (picked == null ||
        !mounted ||
        _c.isClosed ||
        _c.state.currentIndex != playingIndex) {
      return;
    }
    await _applyMirrorPick(index, ep, picked);
  }

  Future<void> _applyMirrorPick(
    int index,
    Episode ep,
    VideoSource picked,
  ) async {
    if (index == _c.state.currentIndex) {
      await _c.switchSource(picked);
    } else {
      setState(() => _watchSeason = seasonOf(ep));
      await _c.openEpisode(index, sourceOverride: picked);
    }
  }

  String? _resolvedWatchDownloadId;
  bool _watchDownloadPending = false;

  Future<void> _downloadWatchEpisode(int index) async {
    if (_watchDownloadPending ||
        index < 0 ||
        index >= _c.episodes.length ||
        widget.localOnly ||
        (widget.showUrl?.isEmpty ?? true)) {
      return;
    }
    _watchDownloadPending = true;
    try {
      final manager = sl<DownloadManager>();
      final episode = _c.episodes[index];
      final category = _c.activeCategory;
      final episodeId = episode.id;
      final downloadShowId = await resolveEpisodeDownloadShowId(
        sourceId: widget.sourceId,
        showUrl: widget.showUrl!,
        knownId: widget.downloadShowId ?? _resolvedWatchDownloadId,
        downloads: manager.all,
        loadShowId: () async => (await sl<CatalogueRepository>().detail(
          widget.showUrl!,
          sourceId: widget.sourceId,
        )).id,
      );
      if (!mounted) return;
      setState(() => _resolvedWatchDownloadId = downloadShowId);
      final record = manager.recordFor(
        widget.sourceId,
        downloadShowId,
        episodeId,
      );
      if (record != null &&
          {
            DownloadStatus.downloading,
            DownloadStatus.paused,
            DownloadStatus.queued,
            DownloadStatus.resolving,
          }.contains(record.status)) {
        EpisodeDownloadIcon.showDownloadMenu(context, manager, record);
        return;
      }
      Future<Map<int, List<Episode>>> resolveEpisodes(String cut) async {
        final episodes = await sl<CatalogueRepository>().episodes(
          widget.showUrl ?? widget.sourceId,
          sourceId: widget.sourceId,
          category: cut,
        );
        return {
          for (final season in episodes.map((ep) => seasonOf(ep) ?? 1).toSet())
            season: episodes
                .where((ep) => (seasonOf(ep) ?? 1) == season)
                .toList(),
        };
      }

      Future<List<VideoSource>> resolve(Episode ep) =>
          sl.isRegistered<CatalogueRepository>()
          ? sl<CatalogueRepository>().sources(
              ep.url,
              sourceId: widget.sourceId,
              fast: false,
            )
          : widget.resolveSources(ep.url);

      final SingleEpisodeDownloadChoice? choice;
      // Real source the Windows dialog's links came from (catalogue titles).
      String? watchResolveSourceId;
      if (playerMenusDocked) {
        // Windows: the same cut/server dialog as the show page, not a phone
        // bottom sheet. The cut only changes which episode list is used.
        final picked = await showDialog<DesktopSingleDownloadChoice>(
          context: context,
          builder: (_) => DesktopSingleDownloadDialog(
            episode: episode,
            season: seasonOf(episode) ?? 1,
            initialCategory: category,
            availableCategories: _c.categories,
            resolveEpisodes: resolveEpisodes,
            resolveSources: (ep, _) => resolve(ep),
            // Same bounded fallback search as the show page; the source that
            // is playing this episode right now is asked first.
            searchSources: sl.isRegistered<CatalogueRepository>()
                ? (ep, cut) => episodeDownloadSourceSearch(
                    episode: ep,
                    category: cut,
                    sourceId: widget.sourceId,
                    preferredSourceId: sl.isRegistered<PlaybackResolver>()
                        ? sl<PlaybackResolver>().resolvedSourceId(
                            ep.url,
                            category: cut,
                          )
                        : null,
                  )
                : null,
          ),
        );
        // Catalogue titles keep their record key; retries ask this source.
        final picked0 = picked?.sourceId;
        watchResolveSourceId =
            picked0 != null &&
                picked0.isNotEmpty &&
                picked0 != widget.sourceId &&
                ZmodeIds.isZ(picked!.episode.url)
            ? picked0
            : null;
        choice = picked == null
            ? null
            : (
                chosen: picked.chosen,
                all: picked.all,
                episode: picked.episode,
                category: picked.category,
              );
      } else {
        choice = await showModalBottomSheet<SingleEpisodeDownloadChoice>(
          context: context,
          backgroundColor: AppColors.surface,
          isScrollControlled: true,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          builder: (_) => EpisodeDownloadSourceSheet(
            title: episode.title,
            episode: episode,
            category: category,
            availableCategories: _c.categories,
            resolveEpisodes: resolveEpisodes,
            resolve: resolve,
          ),
        );
      }
      if (choice == null || !mounted) return;
      final hinted = watchResolveSourceId;
      if (hinted != null) {
        manager.hintResolveSource(
          sourceId: widget.sourceId,
          showId: downloadShowId,
          episodeIds: [choice.episode.id],
          category: choice.category,
          resolveSourceId: hinted,
        );
      }
      if (playerMenusDocked) {
        // Windows: the link was picked by hand in the server dialog, same as
        // the show page, so retries stay on that server and SUB/DUB kind.
        manager.hintPinnedServer(
          sourceId: widget.sourceId,
          showId: downloadShowId,
          episodeId: choice.episode.id,
          category: choice.category,
        );
      }
      await manager.enqueueSource(
        sourceId: widget.sourceId,
        showId: downloadShowId,
        showTitle: widget.showTitle ?? '',
        cover: widget.cover,
        coverHeaders: widget.coverHeaders,
        showUrl: widget.showUrl ?? widget.sourceId,
        category: choice.category,
        episode: choice.episode,
        source: choice.chosen,
        qualityLabel: choice.chosen.quality ?? 'auto',
        fallbacks: choice.all,
        nowMs: DateTime.now().millisecondsSinceEpoch,
        malId: widget.malId,
      );
      if (mounted) showAppToast(context, context.l10n.addedToDownloads);
    } catch (_) {
      if (mounted) {
        showAppToast(context, context.l10n.couldntLoadDownloadOptions);
      }
    } finally {
      _watchDownloadPending = false;
    }
  }

  Widget _buildWatchPage(PlayerState state) {
    final prefs = sl<PlaybackPrefs>();
    _maybeEnrichDescription();
    final header = resolveWatchPageHeader(
      episode: _c.currentEpisode,
      showTitle: widget.showTitle,
      showDescription: widget.showDescription ?? _enrichedDescription,
      isMovie: widget.isMovie,
    );
    final seasonSet = seasonsOf(_c.episodes);
    final seasons = seasonSet.length > 1 ? (seasonSet.toList()..sort()) : null;
    final nextIdx = _upNextIndex();
    Episode? next;
    if (nextIdx != null &&
        nextIdx >= 0 &&
        nextIdx < _c.episodes.length &&
        nextIdx != state.currentIndex) {
      next = _c.episodes[nextIdx];
    }
    final nextNum = next == null ? null : episodeNumberInt(next);
    return PlayerWatchPage(
      video: _buildVideoSurface(),
      skipOverlay: state.loadingSources || state.torrentPhase != null
          ? null
          : (controlsVisible) => StreamBuilder<Duration>(
              stream: _positionBySecond,
              initialData: _c.player.state.position,
              builder: (context, snap) =>
                  _skipButtonFor(
                    snap.data ?? Duration.zero,
                    controlsVisible: controlsVisible,
                  ) ??
                  const SizedBox.shrink(),
            ),
      edgeToEdge: prefs.portraitVideoEdgeToEdge,
      header: header,
      isMovie: widget.isMovie,
      coverHeaders: widget.coverHeaders,
      coverUrl: (_c.currentEpisode.thumbnail?.trim().isNotEmpty ?? false)
          ? _c.currentEpisode.thumbnail!.trim()
          : widget.cover,
      loading: state.loadingSources || state.torrentPhase != null,
      loadingStatus: state.torrentPhase,
      bufferingStream: _c.player.stream.buffering,
      initialBuffering: _c.player.state.buffering,
      firstFrameStream: _c.player.stream.width,
      initialFirstFrame: _c.player.state.width ?? 0,
      ambientFrameStream: _ambientFrames.stream,
      ambientEnabled: sl<PlaybackPrefs>().ambientPlayer,
      positionStream: _c.player.stream.position,
      loadingOverlay: _loadingBackdropBody(
        state.torrentPhase ??
            (state.loadingSources ? 'Finding streams…' : 'Starting playback…'),
        thumb: _c.currentEpisode.thumbnail,
      ),
      previewSource: () {
        final uri = _c.previewUri;
        if (uri == null) return null;
        if (_c.isLocalMedia) {
          return (uri: uri, headers: _c.previewHeaders, local: true);
        }
        final online =
            Platform.isAndroid &&
            !sl<AppMode>().isTv &&
            (uri.startsWith('http'));
        return online
            ? (uri: uri, headers: _c.previewHeaders, local: false)
            : null;
      },
      durationStream: _c.player.stream.duration,
      playingStream: _c.player.stream.playing,
      initialPlaying: _c.player.state.playing,
      initialPosition: _c.player.state.position,
      initialDuration: _c.player.state.duration,
      hasPrevious: state.currentIndex > 0,
      nextThumb: (next?.thumbnail?.trim().isNotEmpty ?? false)
          ? next!.thumbnail!.trim()
          : null,
      nextLabel: next == null || nextNum == null
          ? null
          : (next.season != null ? 'S${next.season} E$nextNum' : 'E$nextNum'),
      nextTitle: next == null
          ? null
          : (episodeDisplayTitle(next, number: nextNum) ??
                (nextNum != null ? 'Episode $nextNum' : next.title)),
      autoplay: prefs.autoplayNext,
      episodes: watchPageEpisodes(
        episodes: _c.episodes,
        currentIndex: state.currentIndex,
        isMovie: widget.isMovie,
        showTitle: widget.showTitle,
        coverFallback: widget.cover,
        season: _watchSeason ?? seasonOf(_c.currentEpisode),
        isWatched: (ep) =>
            widget.resume
                .get(widget.sourceId, widget.showUrl ?? widget.sourceId, ep.id)
                ?.finished ??
            false,
      ),
      seasons: seasons,
      selectedSeason:
          _watchSeason ?? seasonOf(_c.currentEpisode) ?? seasons?.first,
      onSelectSeason: (s) => setState(() => _watchSeason = s),
      serverName: _c.state.active?.label,
      onTogglePlay: _c.togglePlay,
      // Windows: the same seek as the full player (clears the pending resume
      // target, marks a user seek and reaches watch-party guests).
      onSeek: (d) => _windowsDesktopUi ? _c.seekTo(d) : _c.player.seek(d),
      onSeekBy: _locked ? null : _c.seekBy,
      doubleTapSeconds: _seekSeconds,
      onHoldSpeedChanged: !_holdSpeedEnabled || _locked
          ? null
          : (holding) {
              if (_c.isClosed) return;
              if (holding) {
                _rateBeforeHold = rateToRestoreAfterHold(_c.player.state.rate);
                _c.setRate(2.0);
              } else {
                _c.setRate(_rateBeforeHold);
              }
            },
      onPrevious: () => _c.playPrevious(),
      onNext: () => _c.playNext(),
      onFullscreen: _enterFullscreen,
      onMinimize: _minimizeAction == null
          ? null
          // With animations off nothing carried the card to the dock, so the
          // mini player keeps its first-frame wait.
          : () => _minimize(morphed: !MediaQuery.disableAnimationsOf(context)),
      startMinimized: _restoredFromDock,
      minimizeRequests: _minimizeRequests,
      onBack: _windowsDesktopUi
          ? _handleDesktopWatchBack
          : (_minimizeAction ?? _handleCloseRequest),
      // Windows theater page only; the phone page ignores these.
      onShowPage: _showPageAction,
      // Windows: clicking the episode title / show line under the video
      // opens the show page with the video in the floating mini player.
      onTitleTap: _showWithMiniPlayerAction,
      showTitle: widget.showTitle,
      episodeProgress: _windowsDesktopUi ? _watchEpisodeProgress : null,
      skipButtonFor: _windowsDesktopUi && !_locked
          ? (pos) => _skipButtonFor(pos, controlsVisible: true)
          : null,
      onServer: _openSourceSheet,
      onAudio: () => _openAudioSubsSheet(focus: AudioSubsFocus.audio),
      onSubtitles: () => _openAudioSubsSheet(focus: AudioSubsFocus.subtitles),
      onMore: _openWatchMorePanel,
      onSetWatched: _setWatchEpisodeWatched,
      onPlayMirror: widget.localOnly ? null : _playWatchEpisodeMirror,
      downloadButton:
          widget.localOnly ||
              (widget.showUrl?.isEmpty ?? true) ||
              !sl.isRegistered<DownloadManager>()
          ? null
          : (ep) => EpisodeDownloadIcon(
              sourceId: widget.sourceId,
              showId:
                  widget.downloadShowId ??
                  _resolvedWatchDownloadId ??
                  widget.showUrl ??
                  widget.sourceId,
              episodeId: _c.episodes[ep.index].id,
              onTap: () => _downloadWatchEpisode(ep.index),
            ),
      isEpisodeWatched: _watchEpisodeWatched,
      onOpenEpisode: (i) {
        setState(() => _watchSeason = seasonOf(_c.episodes[i]));
        _c.openEpisode(i);
      },
      onComments: _openComingSoonSheet,
      onAutoplayChanged: _setAutoplayNext,
      // Windows theater page: the full player's seek bar, right-click menu,
      // wheel volume over the video, input feedback, volume and speed.
      seekBar: _windowsDesktopUi
          ? StreamBuilder<Duration>(
              stream: _c.player.stream.duration,
              initialData: _c.player.state.duration,
              builder: (context, d) => PlayerSeekBar(
                controller: _c,
                duration: d.data ?? Duration.zero,
                onInteract: () {},
                showTime: false,
              ),
            )
          : null,
      onContextMenu: _windowsDesktopUi ? _showDesktopVideoMenu : null,
      onWheelVolume: _windowsDesktopUi
          ? (step) => _desktopVolumeStep(step * 5.0)
          : null,
      hud: _windowsDesktopUi ? _watchHud : null,
      volumeStream: _windowsDesktopUi ? _userVolumeStream : null,
      initialVolume: _windowsDesktopUi ? _c.userVolume : 100,
      onVolumeChanged: _windowsDesktopUi ? _c.setUserVolume : null,
      onToggleMute: _windowsDesktopUi ? _desktopToggleMute : null,
      rateStream: _c.player.stream.rate,
      initialRate: _c.player.state.rate,
      onSpeed: _windowsDesktopUi ? _openSpeedSheet : null,
      // Windows: full screen and mini player buttons in the page's bar.
      onFullScreen: _windowsDesktopUi ? _toggleDesktopFullScreen : null,
      onMiniPlayer: _windowsDesktopUi ? _popOutToFloatingPlayer : null,
      onPictureInPicture: _windowsDesktopUi ? _toggleDesktopPip : null,
      // Windows: the theatre player's playback stats toggle and panel, on
      // the watch page too. Same open flag, so it carries across layouts.
      onInfo: _windowsDesktopUi && _infoFields.isNotEmpty
          ? () => setState(() => _infoPanelOpen = !_infoPanelOpen)
          : null,
      infoOpen: _infoPanelOpen,
      infoPanel:
          _windowsDesktopUi &&
              !_locked &&
              _infoPanelOpen &&
              _infoFields.isNotEmpty
          ? _InfoOverlay(controller: _c, fields: _infoFields)
          : null,
    );
  }

  /// Saved progress (0..1) for an episode row on the Windows theater page.
  /// Null when nothing was watched yet or the length is unknown.
  double? _watchEpisodeProgress(int index) {
    if (index < 0 || index >= _c.episodes.length) return null;
    final mark = widget.resume.get(
      widget.sourceId,
      widget.showUrl ?? widget.sourceId,
      _c.episodes[index].id,
    );
    if (mark == null || mark.duration.inMilliseconds <= 0) return null;
    return mark.position.inMilliseconds / mark.duration.inMilliseconds;
  }

  // ── Sheets ──────────────────────────────────────────────────────────────

  Future<T?> _sheet<T>(Widget child) {
    // Windows: every in-player menu docks right like Subtitle style.
    if (playerMenusDocked) {
      return showDesktopPlayerPanel<T>(context, builder: (_) => child);
    }
    final portraitMotion =
        _presentation == PlayerPresentation.watchPage &&
        MediaQuery.orientationOf(context) == Orientation.portrait;
    return showModalBottomSheet<T>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      sheetAnimationStyle:
          portraitMotion && MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (_) {
        final surface = _SheetSurface(
          child: SafeArea(top: false, child: child),
        );
        return portraitMotion ? WatchPageMenuEntrance(child: surface) : surface;
      },
    );
  }

  void _openSpeedSheet() {
    const rates = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0, 4.0, 5.0];
    final current = _c.player.state.rate;
    // Chips, not a list. Six rows at 52px each came to 388 — on a 393px-tall
    // landscape phone that's the entire screen, so you were picking a speed
    // with the video completely hidden behind the sheet. One wrapping row is
    // about a fifth of that, and you can see what the speed is doing to the
    // picture while you choose.
    _sheet<void>(
      _SheetChips(
        header: context.l10n.playbackSpeed,
        labels: [
          for (final r in rates) r == 1.0 ? context.l10n.normalSpeed : '${r}x',
        ],
        selected: rates.indexWhere((r) => (current - r).abs() < 0.01),
        onSelect: (i) {
          Navigator.pop(context);
          _c.setRateRemembered(rates[i]);
          _bumpControls();
        },
      ),
    );
  }

  /// Short label for the in-player decoder button.
  static String _shortDecoder(String mode) => switch (mode) {
    'direct' => 'HW',
    'sw' => 'SW',
    'auto' => 'AUTO',
    _ => 'HW+', // copy
  };

  /// In-player decoder switch (top-right). Applies LIVE — mpv re-inits the
  /// decoder in place, so a stuttering/green/black stream can be fixed without
  /// leaving the video.
  void _openDecoderSheet() {
    // Windows names the D3D11 path, the same wording as Settings there.
    final modes = _windowsDesktopUi
        ? kWindowsDecoderOptions
        : const [
            ('copy', 'Hardware+ (recommended)'),
            ('direct', 'Hardware (faster)'),
            ('sw', 'Software (most compatible)'),
            ('auto', 'Auto'),
          ];
    final current = _c.decoderMode;
    _sheet<void>(
      _SheetColumn(
        header: context.l10n.videoDecoder,
        children: [
          for (final (mode, label) in modes)
            _SheetRow(
              label: label,
              active: current == mode,
              onTap: () {
                Navigator.pop(context);
                _c.setDecoder(mode);
                _bumpControls();
                if (mounted) setState(() {});
              },
            ),
        ],
      ),
    );
  }

  /// Netflix-style combined Audio | Subtitles panel (two columns, live
  /// selection without closing). Portrait chips pass [focus] to open on one
  /// column; fullscreen passes nothing and keeps the pair.
  void _openAudioSubsSheet({bool castMode = false, AudioSubsFocus? focus}) {
    if (playerMenusDocked) {
      // Two columns need a wider panel than the single-list menus.
      showDesktopPlayerPanel<void>(
        context,
        width: focus == null ? 640 : 440,
        builder: (_) => _audioSubsSheetBody(castMode: castMode, focus: focus),
      );
      return;
    }
    final portraitMotion =
        _presentation == PlayerPresentation.watchPage &&
        MediaQuery.orientationOf(context) == Orientation.portrait;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      sheetAnimationStyle:
          portraitMotion && MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (_) {
        final surface = _SheetSurface(
          blur: true,
          opacity: 0.82,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          child: SafeArea(
            top: false,
            child: _audioSubsSheetBody(castMode: castMode, focus: focus),
          ),
        );
        return portraitMotion ? WatchPageMenuEntrance(child: surface) : surface;
      },
    );
  }

  /// The Audio | Subtitles menu body, shared by the phone sheet and the
  /// Windows docked panel.
  Widget _audioSubsSheetBody({required bool castMode, AudioSubsFocus? focus}) =>
      _AudioSubsSheet(
        controller: _c,
        focus: focus,
        onInteract: _bumpControls,
        castMode: castMode,
        onSoftSubPicked: (s) => _castSubtitle = s,
        onSubtitlesOff: () => _castSubtitle = null,
        onAfterChange: () {
          unawaited(_maybeRecast());
        },
        onLoadFile: () {
          Navigator.pop(context);
          _loadSubtitleFromFile();
        },
        onSearchOnline: () {
          Navigator.pop(context);
          _openOnlineSubtitleSheet();
        },
        onTranslate: () {
          Navigator.pop(context);
          _openTranslateSheet();
        },
      );

  // ── Translate the active subtitle into a chosen language ──────────────────
  void _openTranslateSheet() {
    final pref = sl<PlaybackPrefs>().translateSubtitleTo;
    _sheet<void>(
      _SheetColumn(
        header: context.l10n.translateSubtitlesTo,
        children: [
          for (final lang in kSubtitleLanguages)
            _SheetRow(
              label: lang.name,
              active: lang.iso1 == pref,
              onTap: () {
                Navigator.pop(context);
                sl<PlaybackPrefs>().setTranslateSubtitleTo(lang.iso1);
                _c.translateCurrentSub(lang.iso1);
                _bumpControls();
              },
            ),
        ],
      ),
    );
  }

  Future<void> _loadSubtitleFromFile() async {
    try {
      final file = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const ['srt', 'vtt', 'ass', 'ssa', 'sub'],
      );
      final path = file?.path;
      if (path != null) {
        await _c.setSubtitleFromFile(path);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(context.l10n.couldNotLoadSubtitle(e.toString())),
          ),
        );
      }
    }
    _bumpControls();
  }

  /// Online subtitle search (OpenSubtitles). Prefills with the show title and,
  /// on tap, downloads the chosen subtitle then applies it to the player.
  void _openOnlineSubtitleSheet() {
    final initialQuery = (widget.showTitle?.trim().isNotEmpty ?? false)
        ? widget.showTitle!.trim()
        : (widget.scrobbleTitle?.trim() ?? '');
    // Windows: the same search, docked right like the other player menus.
    if (playerMenusDocked) {
      showDesktopPlayerPanel<void>(
        context,
        width: 520,
        builder: (_) => _OnlineSubtitleSheet(
          initialQuery: initialQuery,
          // Default the manual search to the preferred language, falling
          // back to English when no preference is set.
          initialLanguage: sl<PlaybackPrefs>().preferredSubtitleLanguage.isEmpty
              ? 'en'
              : sl<PlaybackPrefs>().preferredSubtitleLanguage,
          imdbId: widget.imdbId,
          tmdbId: widget.tmdbId,
          isTv: widget.tmdbIsTv,
          season: _c.currentEpisode.season,
          episode: _c.currentEpisode.number?.toInt(),
          onApply: (path) async {
            await _c.setSubtitleFromFile(path);
            _bumpControls();
          },
        ),
      );
      return;
    }
    showOnlineSubtitleSheet(
      context,
      initialQuery: initialQuery,
      imdbId: widget.imdbId,
      tmdbId: widget.tmdbId,
      onApply: (path) async {
        await _c.setSubtitleFromFile(path);
        _bumpControls();
      },
    );
  }

  void _openQualitySheet() {
    // Prefer adaptive HLS-master variants when present (Auto + variants);
    // otherwise fall back to the distinct per-source qualities (e.g. AllAnime
    // mp4/clock sources that each carry a resolution but no HLS master).
    final List<Widget> rows;
    if (_c.state.qualities.isNotEmpty) {
      rows = [
        _SheetRow(
          label: context.l10n.auto,
          active: _c.state.activeQuality == null,
          onTap: () {
            Navigator.pop(context);
            _c.chooseQuality(null);
            _bumpControls();
          },
        ),
        for (final v in _c.state.qualities)
          _SheetRow(
            label: v.quality,
            active: _c.state.activeQuality?.url == v.url,
            onTap: () {
              Navigator.pop(context);
              _c.chooseQuality(v);
              _bumpControls();
            },
          ),
      ];
    } else if (_c.mediaVideoTracks.length > 1) {
      // No HLS ladder, but mpv found renditions inside the stream itself —
      // this is how a DASH (.mpd) source gets a quality list, since it has no
      // #EXT-X-STREAM-INF lines for us to parse.
      rows = [
        for (final t in _c.mediaVideoTracks)
          _SheetRow(
            label: '${t.h}p',
            active: _c.selectedVideoTrack?.id == t.id,
            onTap: () {
              Navigator.pop(context);
              _c.selectVideoTrack(t);
              _bumpControls();
            },
          ),
      ];
    } else {
      // Neither an HLS ladder nor renditions inside the stream: this file has
      // exactly one video track, so there is no quality to switch. The other
      // resolved sources are separate files on separate servers — they belong
      // in the Sources sheet, not here.
      return;
    }
    if (rows.isEmpty) return;
    _sheet<void>(_SheetColumn(header: context.l10n.quality, children: rows));
  }

  Future<void> _openStremioSourceSheet() async {
    final index = _c.state.currentIndex;
    final episode = _c.currentEpisode;
    final picked = await showStremioEpisodeLinksSheet(
      context,
      manager: sl<StremioManager>(),
      ref: StremioRef.parse(episode.url),
      title: episode.title,
    );
    if (picked == null ||
        !mounted ||
        _c.isClosed ||
        _c.state.currentIndex != index) {
      return;
    }
    await _c.selectSource(picked);
    await _maybeRecast();
    _bumpControls();
  }

  void _openSourceSheet() {
    if (widget.sourceId == stremioSourceId && !widget.localOnly) {
      unawaited(_openStremioSourceSheet());
      return;
    }
    final kinds = availableKinds(_c.state.sources);
    _sheet<void>(
      _SheetColumn(
        header: context.l10n.sources,
        children: [
          for (final k in kinds)
            for (final s in sortByQuality(sourcesForKind(_c.state.sources, k)))
              _SheetRow(
                // Prefer the provider's own per-mirror name (e.g. a HubCloud
                // server) AND append its resolution (e.g. "… · 1080p"), matching
                // how CloudStream shows it; fall back to kind + quality/container
                // when the source has no name of its own.
                label: s.label?.isNotEmpty == true
                    ? _sourceLabelWithQuality(s.label!, s.quality)
                    // Only prefix the audio kind when it's a real sub/dub — an
                    // `unknown` kind (e.g. Aniyomi sources) would otherwise read
                    // as a stray "UNKNOWN •".
                    : '${k != AudioKind.unknown ? '${k.name.toUpperCase()} • ' : ''}'
                          '${s.quality?.isNotEmpty == true ? s.quality : s.container.name}',
                active: s == _c.state.active,
                onLongPress: () => copyPlaybackLink(context, s.url),
                onTap: () async {
                  Navigator.pop(context);
                  await _c.selectSource(
                    s,
                  ); // remembers this source for the title
                  await _maybeRecast();
                  _bumpControls();
                },
              ),
        ],
      ),
    );
  }

  // ── Build ───────────────────────────────────────────────────────────────

  String? get _loadingLogo {
    if (!ThemeController.titleLogo) return null;
    final supplied = widget.loadingLogo;
    if (supplied != null && supplied.trim().isNotEmpty) return supplied;
    if (!sl.isRegistered<TitleLogoService>()) return null;
    final item = mediaItemForPlayback(
      sourceId: widget.sourceId,
      showTitle: widget.showTitle,
      showUrl: widget.showUrl,
      tmdbId: widget.tmdbId,
      tmdbIsTv: widget.tmdbIsTv,
    );
    return item == null ? null : sl<TitleLogoService>().cachedLogoFor(item);
  }

  double? _lastCacheBytes;
  DateTime? _lastCacheAt;

  /// Bytes/s for the startup loader. `cache-speed` is 0 for HLS (ffmpeg does
  /// the fetching, not mpv's stream layer), so fall back to how fast the
  /// demuxer cache is growing between two polls.
  Future<String?> _loadingSpeed() async {
    final direct = double.tryParse(await _c.mpvStat('cache-speed') ?? '') ?? 0;
    if (direct > 0) return '$direct';
    final fw = double.tryParse(
      await _c.mpvStat('demuxer-cache-state/fw-bytes') ?? '',
    );
    final now = DateTime.now();
    final prev = _lastCacheBytes;
    final at = _lastCacheAt;
    _lastCacheBytes = fw;
    _lastCacheAt = now;
    if (fw == null || prev == null || at == null || fw < prev) return null;
    final secs = now.difference(at).inMilliseconds / 1000;
    return secs <= 0 ? null : '${(fw - prev) / secs}';
  }

  /// The startup loader: artwork, title and status.
  ///
  /// [onBack] (Windows only) adds the overlay-style back arrow top-left plus
  /// Esc / mouse back, so a slow or stuck resolve can always be left.
  /// [handleMouseBack] is false inside DesktopPlayerInput, which already maps
  /// the mouse back button (two handlers would pop twice).
  Widget _loadingBackdropBody(
    String label, {
    String? thumb,
    VoidCallback? onBack,
    bool handleMouseBack = false,
  }) {
    if (_windowsDesktopUi) {
      return _windowsLoadingBackdropBody(
        label,
        thumb: thumb,
        onBack: onBack,
        handleMouseBack: handleMouseBack,
      );
    }
    final backdrop = (widget.loadingBackdrop ?? '').trim();
    final cover = (widget.cover ?? '').trim();
    final thumbnail = (thumb ?? '').trim();

    Widget artwork(String url, {required Widget fallback}) {
      if (url.isEmpty) return fallback;
      return CachedNetworkImage(
        imageUrl: url,
        httpHeaders: playbackArtworkHeaders(url, cover, widget.coverHeaders),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        memCacheWidth: 1080,
        errorWidget: (_, _, _) => fallback,
      );
    }

    const background = ColoredBox(color: Colors.black);
    // Show backdrop first, then the episode frame, then the cover.
    final art = artwork(
      backdrop,
      fallback: artwork(
        thumbnail == backdrop ? '' : thumbnail,
        fallback: artwork(
          cover == backdrop || cover == thumbnail ? '' : cover,
          fallback: background,
        ),
      ),
    );
    final body = Stack(
      fit: StackFit.expand,
      children: [
        background,
        art,
        // Light at the top, heavy at the bottom, so the logo and status stay
        // legible while the artwork still reads.
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, 0.35, 0.7, 1],
              colors: [
                Color(0x4D000000),
                Color(0x99000000),
                Color(0xCC000000),
                Color(0xE6000000),
              ],
            ),
          ),
        ),
        PlaybackLoadingTitle(
          title: widget.showTitle ?? '',
          logo: _loadingLogo,
          status: label,
          speed: _ready ? _loadingSpeed : null,
        ),
        if (onBack != null)
          Positioned(
            top: 0,
            left: 0,
            child: PlayerBackButton(onPressed: onBack),
          ),
      ],
    );
    if (onBack == null) return body;
    return PlayerBackScope(
      onBack: onBack,
      handleMouseBack: handleMouseBack,
      onEscape: _stateEscape,
      child: body,
    );
  }

  /// Windows loading body: the episode thumbnail (or the cover) under a dark
  /// scrim with the branded spinner and [label] in the centre, plus the back
  /// arrow when [onBack] is set.
  Widget _windowsLoadingBackdropBody(
    String label, {
    String? thumb,
    VoidCallback? onBack,
    bool handleMouseBack = false,
  }) {
    final img = (thumb?.trim().isNotEmpty ?? false)
        ? thumb!.trim()
        : (widget.cover ?? '').trim();
    final body = Stack(
      fit: StackFit.expand,
      children: [
        if (img.isNotEmpty)
          CachedNetworkImage(
            imageUrl: img,
            httpHeaders: widget.coverHeaders,
            fit: BoxFit.cover,
            // It's a dimmed, scrimmed backdrop behind the video — no need to
            // hold the full-res poster in memory.
            memCacheWidth: 1080,
            errorWidget: (c, u, e) => const ColoredBox(color: Colors.black),
            placeholder: (c, u) => const ColoredBox(color: Colors.black),
          ),
        // Scrim (top→bottom) so the spinner + label stay legible over art.
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x99000000), Color(0xCC000000)],
            ),
          ),
        ),
        Center(child: BrandLoader(label: label)),
        if (onBack != null)
          Positioned(
            top: 0,
            left: 0,
            child: PlayerBackButton(onPressed: onBack),
          ),
      ],
    );
    if (onBack == null) return body;
    return PlayerBackScope(
      onBack: onBack,
      handleMouseBack: handleMouseBack,
      onEscape: _stateEscape,
      child: body,
    );
  }

  /// Windows: back from a player state without the controls overlay
  /// (loading, error). Same as the player's Esc / mouse back: the mini
  /// player restores the window first, otherwise the player closes.
  void _stateBack() {
    if (!mounted) return;
    if (DesktopWindow.miniPlayer.value) {
      unawaited(DesktopWindow.exitMiniPlayer());
      return;
    }
    Navigator.of(context).maybePop();
  }

  /// Windows: Esc on those states. Leaves fullscreen first, then
  /// [_stateBack], exactly like the player's own Esc ('player.exit').
  void _stateEscape() {
    unawaited(() async {
      if (await DesktopWindow.exitFullscreen()) return;
      _stateBack();
    }());
  }

  /// [_stateBack] on Windows, null (no back affordance) on phone.
  VoidCallback? get _desktopStateBack => _windowsDesktopUi ? _stateBack : null;

  /// Windows: the theater watch page while the player is still being set up
  /// (episode list resolving, no cubit yet). It used to be a full-window
  /// "Loading…" cover that only then turned into the watch page. Now the
  /// page itself opens at once: header, the small player showing the cover
  /// with its loading spinner, the title and details, and the episode list
  /// when it is already known. Nothing here touches the not-yet-built cubit;
  /// the buttons do nothing until the real page takes over.
  Widget _desktopWatchPageLoadingShell() {
    final page = desktopWatchLoadingPage(
      episodes: widget.episodes,
      startIndex: widget.startIndex,
      showTitle: widget.showTitle,
      showDescription: widget.showDescription,
      cover: widget.cover,
      coverHeaders: widget.coverHeaders,
      isMovie: widget.isMovie,
      autoplay: sl<PlaybackPrefs>().autoplayNext,
      onBack: _stateBack,
    );
    return Scaffold(
      backgroundColor: Colors.black,
      // Built before DesktopPlayerInput exists, so this state handles Esc
      // and the mouse back button itself.
      body: PlayerBackScope(
        onBack: _stateBack,
        handleMouseBack: true,
        onEscape: _stateEscape,
        child: page,
      ),
    );
  }

  Widget _watchPageLoadingShell() {
    final episodes = widget.episodes;
    final initialThumb = episodes.isEmpty
        ? null
        : episodes[widget.startIndex.clamp(0, episodes.length - 1)].thumbnail;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: SizedBox(
                  height: ((MediaQuery.sizeOf(context).width - 24) * 9 / 16)
                      .clamp(0.0, MediaQuery.sizeOf(context).height * 0.38),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _loadingBackdropBody(
                        'Finding streams…',
                        thumb: initialThumb,
                      ),
                      Positioned(
                        top: 6,
                        left: 6,
                        child: WatchPlayerButton(
                          icon: Icons.arrow_back_ios_new_rounded,
                          label: context.l10n.back,
                          size: 32,
                          iconSize: 18,
                          onTap: () => Navigator.of(context).maybePop(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              // Placeholder bar, never the title: the loader above carries the
              // logo / show name, and a second copy here was the stray title.
              child: const _ShellBar(width: 220, height: 18),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: _ShellBar(width: 140, height: 12),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: _ShellBar(width: 110, height: 16),
            ),
            Expanded(
              child: ListView.builder(
                physics: const NeverScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                itemCount: 5,
                itemBuilder: (_, _) => const Padding(
                  padding: EdgeInsets.symmetric(vertical: 10),
                  child: Row(
                    children: [
                      _ShellBar(width: 116, height: 65, radius: 10),
                      SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _ShellBar(width: double.infinity, height: 14),
                            SizedBox(height: 6),
                            _ShellBar(width: 120, height: 12),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_docked) return _buildVideoSurface();
    final route = ModalRoute.of(context);
    // Callers that hand us a resolver (Continue Watching, history, search…)
    // need a visible instant "loading" state: the episode list is still on the
    // wire, so the handoff route alone would leave a dead, silent screen.
    // Cover art + spinner on BLACK — the native player's own loading look —
    // until its Activity covers this route. Detail passes episodes directly
    // and keeps the invisible handoff (no flash).
    if (_chosenPlayer == PlaybackPrefs.androidPlayerId &&
        widget.episodesResolver != null &&
        !_ready) {
      // Gone once the native player shows its first frame: from then on the
      // window above is see-through while dragged, and this must not show.
      return ValueListenableBuilder<bool>(
        valueListenable: phoneNativeStarted,
        builder: (context, started, _) => started
            ? const SizedBox.shrink()
            : Scaffold(
                backgroundColor: Colors.black,
                body: _loadingBackdropBody(context.l10n.loading),
              ),
      );
    }
    if (_chosenPlayer == PlaybackPrefs.androidPlayerId &&
        ((route is EpisodePlayerRoute && route.nativeHandoff) ||
            widget.onEngineChange != null)) {
      return const SizedBox.shrink();
    }
    // A Watch Together join that couldn't resolve the room's source — explain
    // it clearly instead of a blank/bouncing screen.
    if (_loadError != null) {
      final errorBody = SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.cloud_off, color: Colors.white54, size: 44),
                const SizedBox(height: 14),
                Text(
                  _loadError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, height: 1.4),
                ),
                const SizedBox(height: 18),
                FilledButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: Text(context.l10n.back),
                ),
              ],
            ),
          ),
        ),
      );
      return Scaffold(
        backgroundColor: Colors.black,
        // Windows: Esc / mouse back leave too (built outside
        // DesktopPlayerInput, so the player's own handling is absent; the
        // scope also keeps the app-wide handlers from acting a second time).
        body: _windowsDesktopUi
            ? PlayerBackScope(
                onBack: _stateBack,
                onEscape: _stateEscape,
                child: errorBody,
              )
            : errorBody,
      );
    }
    // Still resolving the episode list (instant-nav path) — the portrait
    // shell in watch mode (same boxed surface + skeleton rows, no fullscreen
    // cover interlude), the branded loader otherwise. Either way we never
    // touch the not-yet-created cubit.
    if (!_ready) {
      // Windows skips the phone portrait shell. Opening on the watch page,
      // it shows the real theater layout straight away (see
      // [_desktopWatchPageLoadingShell]); the full window layout keeps the
      // branded loader.
      if (_watchPageEnabled &&
          _windowsDesktopUi &&
          _presentation == PlayerPresentation.watchPage) {
        return _desktopWatchPageLoadingShell();
      }
      if (_watchPageEnabled && !_windowsDesktopUi) {
        return _watchPageLoadingShell();
      }
      return Scaffold(
        backgroundColor: Colors.black,
        // Built before DesktopPlayerInput exists, so this state handles the
        // mouse back button itself (Windows).
        body: _loadingBackdropBody(
          'Loading…',
          onBack: _desktopStateBack,
          handleMouseBack: true,
        ),
      );
    }
    // One tooltip style for everything in the player, set here rather than on
    // each Tooltip: the top bar's stock IconButtons build their own from the
    // `tooltip:` property, so per-widget styling would leave those on Material's
    // default grey while ours were dark. Theming the whole subtree catches both.
    final tooltipScaffold = TooltipTheme(
      data: TooltipThemeData(
        decoration: BoxDecoration(
          // Same family as the control chips, just opaque enough to stay
          // readable over a bright frame — 0.3 like the bars would vanish.
          color: Colors.black.withValues(alpha: 0.82),
          borderRadius: BorderRadius.circular(10),
        ),
        textStyle: AppText.caption.copyWith(
          color: Colors.white,
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        margin: const EdgeInsets.symmetric(horizontal: 12),
      ),
      child: Scaffold(
        // The watch page paints its own black and fades it while it is dragged
        // into the mini player; a black Scaffold under it would hide the app
        // that is meant to show through.
        backgroundColor:
            _presentation == PlayerPresentation.watchPage &&
                _c.state.error == null
            ? Colors.transparent
            : Colors.black,
        body: BlocConsumer<PlayerCubit, PlayerState>(
          bloc: _c,
          // Nothing ever played: this episode is a dead end, so say so in a
          // dialog and hand the viewer back where they came from rather than
          // leaving them on a black screen they have to press Back on. A
          // failure PARTWAY through keeps the in-place error below — they are
          // already watching something, and yanking them out would lose it.
          listener: (context, state) {
            if (state.error != null && !_c.everStarted) {
              _handleDeadEnd(state.error!);
            }
          },
          builder: (context, state) {
            // Inside the PiP window: render ONLY the video — no overlay, no
            // gestures, no controls. The same controller keeps the texture live.
            if (_inPip) {
              return Center(
                child: Video(
                  controller: _c.videoController,
                  controls: NoVideoControls,
                  fit: BoxFit.contain,
                ),
              );
            }
            // Portrait watch page (phone only): the stable surface on top,
            // episode info below. It stays up through source resolves — the
            // loading spinner sits on the mini player instead of a black
            // loader screen, and the header is already the new episode
            // (the cubit emits the index before resolving). Torrent progress
            // stays in the miniplayer; errors keep their screen below.
            // Windows mini player always shows the plain video: a theater
            // page cannot fit a 480x270 window.
            final mini = _windowsDesktopUi && DesktopWindow.miniPlayer.value;
            if (_presentation == PlayerPresentation.watchPage &&
                state.error == null &&
                !mini) {
              return _buildWatchPage(state);
            }
            if (state.loadingSources) {
              return _loadingBackdropBody(
                _windowsDesktopUi
                    ? 'Finding the best source…'
                    : 'Finding streams…',
                thumb: _c.currentEpisode.thumbnail,
                onBack: _desktopStateBack,
              );
            }
            // Torrent source buffering: "Finding peers…" / "Buffering N%".
            if (state.torrentPhase != null) {
              return _loadingBackdropBody(
                state.torrentPhase!,
                thumb: _c.currentEpisode.thumbnail,
                onBack: _desktopStateBack,
              );
            }
            if (state.error != null) {
              // Windows adds a back arrow + Esc; phone keeps the view below.
              // DesktopPlayerInput already maps the mouse back button.
              if (_windowsDesktopUi) {
                return PlayerErrorView(
                  message: state.error!,
                  onRetry: () => _c.openEpisode(state.currentIndex),
                  onBack: _desktopStateBack,
                  onEscape: _stateEscape,
                  handleMouseBack: false,
                );
              }
              return Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.error_outline,
                        size: 40,
                        color: AppColors.textTertiary,
                      ),
                      const SizedBox(height: 12),
                      // First line is the headline, the rest is what actually
                      // happened. Kept as one string in the state and split here
                      // so the controller stays free of presentation — and so a
                      // message with no second line still renders fine.
                      Text(
                        state.error!.split('\n').first,
                        style: AppText.title.copyWith(fontSize: 17),
                        textAlign: TextAlign.center,
                      ),
                      if (state.error!.contains('\n')) ...[
                        const SizedBox(height: 6),
                        Text(
                          state.error!.split('\n').skip(1).join('\n'),
                          style: AppText.body.copyWith(
                            color: AppColors.textSecondary,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ],
                      const SizedBox(height: 16),
                      TextButton(
                        onPressed: () => _c.openEpisode(state.currentIndex),
                        child: Text(
                          'Try again',
                          style: AppText.body.copyWith(color: AppColors.accent),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }
            // Reset any pinch-zoom when the episode changes.
            if (_zoomIndex != state.currentIndex) {
              _zoomIndex = state.currentIndex;
              _zoom = 1.0;
              _zoomPan = Offset.zero;
            }
            // Passive Listener tracks raw pointers for pinch-to-zoom so it never
            // competes with the 1-finger gesture detector inside the Stack.
            final surface = Listener(
              onPointerDown: _onPointerDown,
              // Windows: moving the mouse shows the controls.
              onPointerHover: _windowsDesktopUi ? (_) => _bumpControls() : null,
              onPointerMove: _onPointerMove,
              onPointerUp: _onPointerUp,
              onPointerCancel: _onPointerUp,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  WatchPageRotationPreview(
                    pull: _fullscreenRotationPull,
                    child: _buildVideoSurface(),
                  ),

                  // 2. Input layer — D-pad on TV; touch gestures on phone.
                  // On TV: PlayerTvControls owns the Focus/key-handler + bottom bar.
                  // On phone: existing gesture surface (unchanged).
                  if (sl<AppMode>().isTv)
                    Positioned.fill(
                      child: PlayerTvControls(
                        onTogglePlay: _c.togglePlay,
                        onSeekBy: _c.seekBy,
                        onSpeed: _openSpeedSheet,
                        onAudioSubs: _openAudioSubsSheet,
                        onQuality: _openQualitySheet,
                        showQuality:
                            state.qualities.isNotEmpty ||
                            _c.mediaVideoTracks.length > 1,
                        onSources: _openSourceSheet,
                        onFit: _cycleFit,
                        onNext: _c.hasPlayableNext ? () => _c.playNext() : null,
                        onBack: () => Navigator.of(context).maybePop(),
                        onInfo: _infoFields.isEmpty
                            ? null
                            : () => setState(
                                () => _infoPanelOpen = !_infoPanelOpen,
                              ),
                        showInfo: _infoFields.isNotEmpty,
                        infoOpen: _infoPanelOpen,
                        playingStream: _c.player.stream.playing,
                        initialPlaying: _c.player.state.playing,
                        barVisible: _tvBarVisible,
                        onBarChange: (v) => setState(() => _tvBarVisible = v),
                        positionStream: _c.player.stream.position,
                        durationStream: _c.player.stream.duration,
                        initialPosition: _c.player.state.position,
                        initialDuration: _c.player.state.duration,
                        skipInfoFor: (pos) {
                          for (final iv in _c.currentSkips) {
                            if (pos >= iv.start &&
                                pos < iv.end - const Duration(seconds: 1)) {
                              return (
                                label: isRecapSkip(iv.type)
                                    ? 'Skip recap'
                                    : iv.type == 'ed'
                                    ? 'Skip ending'
                                    : 'Skip opening',
                                onSkip: () => _c.seekTo(iv.end),
                              );
                            }
                          }
                          return null;
                        },
                      ),
                    )
                  else if (_locked)
                    // Locked: a single tap reveals the unlock button, nothing else.
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _toggleControls,
                      ),
                    )
                  else
                    // Phone: drags + long-press live on a bottom layer; taps live on
                    // three zones stacked ABOVE it. Keeping tap off the drag detector
                    // is the fix — a tap no longer competes with (and loses to) a pan
                    // in the gesture arena, so show/hide is instant and reliable. The
                    // centre zone is tap-only (instant toggle); the side zones add
                    // double-tap-to-seek. Vertical = brightness/volume, horizontal =
                    // scrub, long-press = 2× speed.
                    Positioned.fill(
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          // Drag + long-press layer (opaque, no tap handler).
                          //
                          // Inset from the top and bottom rather than filling
                          // the screen. Opaque means this claims a swipe before
                          // the system sees it, and filling the screen turned a
                          // pull-down from the top edge into a brightness or
                          // volume drag instead of the notification shade, with
                          // the picture dimming to nothing on the way. Same at
                          // the bottom against the home bar.
                          //
                          // Leaving those two bands uncovered is the only thing
                          // that works: by the time [_onVDragStart] could turn
                          // the touch down, this recognizer has already won the
                          // gesture arena and the swipe is eaten either way.
                          //
                          // Taps are untouched. They are their own translucent
                          // layer below this one, still covering the whole
                          // screen, so show/hide and double-tap seek still work
                          // right up to the edges.
                          Positioned(
                            left: 0,
                            right: 0,
                            top: _kEdgeBand,
                            bottom: _bottomBand(context),
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onLongPressStart: _holdSpeedEnabled
                                  ? (_) {
                                      _rateBeforeHold = rateToRestoreAfterHold(
                                        _c.player.state.rate,
                                      );
                                      _c.setRate(2.0);
                                      setState(() => _holding = true);
                                    }
                                  : null,
                              onLongPressEnd: _holdSpeedEnabled
                                  ? (_) {
                                      _c.setRate(_rateBeforeHold);
                                      setState(() => _holding = false);
                                    }
                                  : null,
                              onVerticalDragDown: _onVDragDown,
                              onVerticalDragStart: _onVDragStart,
                              onVerticalDragUpdate: _onVDragUpdate,
                              onVerticalDragEnd: _onVDragEnd,
                              onVerticalDragCancel: () {
                                _fullscreenExitStartY = null;
                                _fullscreenRotationPull.value = 0;
                              },
                              // Nulled rather than no-op'd when the setting is off:
                              // a live recognizer still joins the gesture arena and
                              // would swallow any tap that drifted sideways, so the
                              // controls would stop toggling on a slightly sloppy tap.
                              onHorizontalDragStart: _swipeSeekEnabled
                                  ? _onHDragStart
                                  : null,
                              onHorizontalDragUpdate: _swipeSeekEnabled
                                  ? _onHDragUpdate
                                  : null,
                              onHorizontalDragEnd: _swipeSeekEnabled
                                  ? _onHDragEnd
                                  : null,
                            ),
                          ),
                          // Tap zones — translucent so drags still reach the layer
                          // below. Thirds match the old seek trigger areas. The
                          // SizedBox.expand gives each zone a full-height hit area.
                          // All three carry a bare onTap (no double-tap recognizer,
                          // which would hold the arena and stall every single tap by
                          // 300ms); _tapZone sorts toggle from seek itself.
                          //
                          // Windows: play / pause on the first click with no
                          // double-click wait; a quick second click undoes it
                          // and toggles fullscreen (restores the window in the
                          // mini player). Right-click opens the player menu at
                          // the pointer, and dragging the mini player moves its
                          // window.
                          if (_windowsDesktopUi)
                            Positioned.fill(
                              child: DesktopVideoPointer(
                                key: const ValueKey('player-video-click'),
                                onToggle: _c.togglePlay,
                                onDoubleClick: mini
                                    ? DesktopWindow.exitMiniPlayer
                                    : DesktopWindow.toggleFullscreen,
                                onContextMenu: _showDesktopVideoMenu,
                                onDragStart: mini
                                    ? (_) => DesktopWindow.startDrag()
                                    : null,
                              ),
                            )
                          else
                            Row(
                              children: [
                                Expanded(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.translucent,
                                    onTap: () => _tapZone(-1),
                                    child: const SizedBox.expand(),
                                  ),
                                ),
                                Expanded(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.translucent,
                                    onTap: () => _tapZone(0),
                                    child: const SizedBox.expand(),
                                  ),
                                ),
                                Expanded(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.translucent,
                                    onTap: () => _tapZone(1),
                                    child: const SizedBox.expand(),
                                  ),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),

                  // 3. Buffering spinner when controls are hidden. Faded in/out
                  // (not hard-popped) so a quick stall doesn't flash the spinner.
                  StreamBuilder<bool>(
                    stream: _c.player.stream.buffering,
                    builder: (context, snap) {
                      final show =
                          (snap.data ?? _c.player.state.buffering) &&
                          (_c.player.state.width ?? 0) > 0 &&
                          !_controlsVisible;
                      return IgnorePointer(
                        child: AnimatedOpacity(
                          opacity: show ? 1 : 0,
                          duration: const Duration(milliseconds: 150),
                          // The spinner is kept mounted (so it can fade), but a
                          // CircularProgressIndicator spins forever via a repeating
                          // ticker — which scheduled a Flutter frame every vsync and
                          // pinned the whole player at 60fps even while invisible and
                          // the video sat idle. TickerMode freezes it unless it's
                          // actually showing, letting the panel fall to the video's
                          // real rate. The AnimatedOpacity's own ticker is outside
                          // this, so the fade still plays.
                          child: TickerMode(
                            enabled: show,
                            child: Center(
                              child: SizedBox(
                                width: 36,
                                height: 36,
                                child: CircularProgressIndicator(
                                  color: AppColors.accent,
                                  strokeWidth: 2.5,
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),

                  // 3b. Transient status toast (e.g. auto-failover "Switching
                  // server…" when a started source stalls), pinned near the top.
                  ValueListenableBuilder<String?>(
                    valueListenable: _c.toast,
                    builder: (context, msg, _) {
                      if (msg == null) return const SizedBox.shrink();
                      return Positioned(
                        top: 16,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.8),
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                msg,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),

                  // 4. Double-tap seek indicator: an edge gradient
                  // wash on the tapped side + an icon disc + the running total,
                  // sliding/fading in. Re-keyed per tap so it replays each time.
                  if (_seekSide != 0)
                    _SeekIndicator(
                      key: ValueKey(_seekTick),
                      side: _seekSide,
                      accumSeconds: _seekAccum,
                    ),

                  // 4b. Brightness / volume HUD (MX/CloudStream-style) while swiping —
                  // a side-rail bar pinned to the half being swiped; fades out on
                  // release (auto-hide).
                  IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _hudVisible ? 1 : 0,
                      duration: Duration(milliseconds: _hudVisible ? 120 : 260),
                      curve: Curves.easeOut,
                      child: Align(
                        // Show the indicator on the OPPOSITE side to the swiping
                        // finger, so your hand doesn't cover it: brightness (left
                        // swipe) → right rail; volume (right swipe) → left rail.
                        alignment: _hudIsBrightness
                            ? const Alignment(
                                0.88,
                                0.0,
                              ) // brightness → RIGHT rail
                            : const Alignment(-0.88, 0.0), // volume → LEFT rail
                        child: _AdjustHud(
                          value: _hudValue,
                          isBrightness: _hudIsBrightness,
                        ),
                      ),
                    ),
                  ),

                  // 5. 2x-hold chip (top-center). Same translucent-black chip as
                  // the bottom bar rather than the old opaque surface2 block with
                  // accent text. Carried a little more alpha than those, though:
                  // holding for 2x doesn't raise the controls, so this sits on raw
                  // video with no scrim under it to help legibility.
                  if (_holding)
                    Positioned(
                      top: 12,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(13),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.fast_forward_rounded,
                                  color: Colors.white,
                                  size: 18,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '2×',
                                  style: AppText.caption.copyWith(
                                    color: Colors.white,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    height: 1.1,
                                    letterSpacing: 0.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),

                  // 4c. Horizontal drag-to-seek time bubble.
                  if (_hSeeking)
                    Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.62),
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 10,
                          ),
                          child: Text(
                            '${_fmtDur(_hSeekTarget)} / ${_fmtDur(_duration)}',
                            style: AppText.headline.copyWith(
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),

                  // 6. Controls overlay (phone only — TV uses PlayerTvControls above).
                  // Windows mini player: compact hover-only controls.
                  if (mini)
                    Positioned.fill(child: _desktopMiniControls())
                  else if (!sl<AppMode>().isTv && !_locked)
                    AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      // Snappy pop-in, gentle fade-out; eased so it reads as fast.
                      duration: Duration(
                        milliseconds: _controlsVisible ? 160 : 240,
                      ),
                      curve: Curves.easeOutCubic,
                      child: IgnorePointer(
                        ignoring: !_controlsVisible,
                        child: _ControlsOverlay(
                          controller: _c,
                          state: state,
                          visible: _controlsVisible,
                          showTitle: widget.showTitle,
                          // Windows: a film (one item) shows only its title,
                          // no "E1" line. Phone: always false.
                          isMovie:
                              _windowsDesktopUi &&
                              widget.isMovie &&
                              _c.episodes.length <= 1,
                          duration: _duration,
                          zoomLabel: _fits[_fitIndex].$2,
                          onDurationChanged: (d) {
                            if (mounted && d != _duration) {
                              setState(() => _duration = d);
                            }
                          },
                          onInteract: _bumpControls,
                          onRotate: _toggleOrientation,
                          portraitMode: _portraitMode,
                          onBack: _handlePlayerBack,
                          onShowPage: _showPageAction,
                          // Windows: on-screen back / forward buttons that
                          // seek by the arrow-key step and show the same seek
                          // indicator. Null on phone (no buttons).
                          onSeekStep: _windowsDesktopUi ? _desktopSeek : null,
                          seekStepSeconds: sl<PlaybackPrefs>().tvSeekSeconds,
                          onSpeed: _openSpeedSheet,
                          onAudioSubs: _openAudioSubsSheet,
                          onQuality: _openQualitySheet,
                          onSources: _openSourceSheet,
                          onLock: _toggleLock,
                          onSettings: _openSettings,
                          barConfig: _barConfig,
                          onZoom: _cycleFit,
                          onMinimize: _minimizeAction,
                          onPip: _pipSupported
                              ? _enterPip
                              // Windows: the PiP control / More row opens the
                              // mini player.
                              : (_windowsDesktopUi
                                    ? _popOutToFloatingPlayer
                                    : null),
                          // Windows: theatre and mini player buttons in the
                          // bottom bar (theatre and full screen).
                          onTheatre: _windowsDesktopUi
                              ? _toggleDesktopTheatre
                              : null,
                          onMiniPlayer: _windowsDesktopUi
                              ? _popOutToFloatingPlayer
                              : null,
                          // Windows: picture-in-picture, next to it.
                          onPictureInPicture: _windowsDesktopUi
                              ? _toggleDesktopPip
                              : null,
                          fullScreen:
                              _windowsDesktopUi &&
                              DesktopWindow.fullscreen.value,
                          onSwitchPlayer: _canSwitchToNative
                              ? _switchToNativePlayer
                              : null,
                          onSleep: _openSleepSheet,
                          sleepActive: _sleepActive,
                          decoderLabel: _shortDecoder(_c.decoderMode),
                          onDecoder: _openDecoderSheet,
                          onEpisodes: _c.episodes.length > 1
                              ? _openEpisodesPanel
                              : null,
                          onPrev: _c.state.currentIndex > 0
                              ? () {
                                  _c.playPrevious();
                                  _bumpControls();
                                }
                              : null,
                          megaSkipEnabled: _megaSkipEnabled,
                          megaSkipSeconds: _megaSkipSeconds,
                          onMegaSkip: _megaSkip,
                          onChat: (_room.room != null)
                              ? () => setState(() => _chatOpen = !_chatOpen)
                              : null,
                          onInfo: _infoFields.isEmpty
                              ? null
                              : () {
                                  setState(
                                    () => _infoPanelOpen = !_infoPanelOpen,
                                  );
                                  _bumpControls();
                                },
                          infoOpen: _infoPanelOpen,
                          showQuality: _alwaysShowQuality,
                          onScreenshot: _captureScreenshot,
                          onEnhance: _openEnhanceSheet,
                          enhanceActive:
                              sl<PlaybackPrefs>().videoShaderStyle != 'off',
                          onColorProfile: _openColorProfileSheet,
                          ambientActive: sl<PlaybackPrefs>().ambientPlayer,
                          onAmbientToggle: _toggleAmbientPlayer,
                        ),
                      ),
                    )
                  else if (!sl<AppMode>()
                      .isTv) // phone locked: show unlock button
                    AnimatedOpacity(
                      opacity: _controlsVisible ? 1 : 0,
                      duration: Duration(
                        milliseconds: _controlsVisible ? 160 : 240,
                      ),
                      curve: Curves.easeOutCubic,
                      child: IgnorePointer(
                        ignoring: !_controlsVisible,
                        child: Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _RoundIconButton(
                                icon: Icons.lock_rounded,
                                onTap: _toggleLock,
                                semanticLabel: 'Unlock controls',
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'Tap to unlock',
                                style: AppText.caption.copyWith(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                  // 6b. Player info overlay ("stats for nerds") — the fields the
                  // user ticked in Settings, toggled by the ⓘ button (top-left,
                  // below the top bar on phone; Info button in the bar on TV).
                  // Persists until toggled off.
                  if (!_locked && _infoPanelOpen && _infoFields.isNotEmpty)
                    Positioned(
                      left: 16,
                      top: MediaQuery.of(context).padding.top + 58,
                      child: IgnorePointer(
                        child: _InfoOverlay(
                          controller: _c,
                          fields: _infoFields,
                        ),
                      ),
                    ),

                  // 6b-iii. Camera flash on screenshot capture.
                  Positioned.fill(
                    child: IgnorePointer(
                      child: AnimatedOpacity(
                        opacity: _flashing ? 0.85 : 0,
                        duration: const Duration(milliseconds: 110),
                        child: const ColoredBox(color: Colors.white),
                      ),
                    ),
                  ),

                  // 6c. Manual skip action for the current segment.
                  if (!_locked && !_upNext && !sl<AppMode>().isTv)
                    StreamBuilder<Duration>(
                      stream: _positionBySecond,
                      builder: (context, snap) {
                        final btn = _skipButtonFor(
                          snap.data ?? Duration.zero,
                          controlsVisible: _controlsVisible,
                        );
                        if (btn == null) return const SizedBox.shrink();
                        // Windows: the controls show on mouse move and hide
                        // when it stops, which moved the pill out from under a
                        // parked mouse right before the click. The host holds
                        // it still while hovered, at one fixed spot above the
                        // controls' measured height, shown or not.
                        if (_windowsDesktopUi) {
                          return ValueListenableBuilder<double>(
                            valueListenable: _controlsBottomBlockHeight,
                            builder: (context, block, child) {
                              final inset = MediaQuery.paddingOf(
                                context,
                              ).bottom;
                              return DesktopSkipPillHost(
                                key: const ValueKey('theatre-skip-pill'),
                                right: 44,
                                bottom: block > 0
                                    ? inset + block + 14 + 12
                                    : inset + 72,
                                child: child!,
                              );
                            },
                            child: btn,
                          );
                        }
                        // Sit low (Netflix-style) while watching; slide up above the
                        // seek bar when the controls are showing so they never clash.
                        return AnimatedAlign(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOut,
                          alignment: Alignment(
                            0.94,
                            _controlsVisible ? 0.4 : 0.74,
                          ),
                          child: btn,
                        );
                      },
                    ),

                  // 6c-ii. MegaSkip lives in the control bar (above the seek bar)
                  // inside _ControlsOverlay — see its `megaSkip*` params below.

                  // 6c-iii. Brief centered "+Ns" flash right after a MegaSkip tap.
                  if (_megaFlash)
                    IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.7),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.keyboard_double_arrow_right_rounded,
                                color: Colors.white,
                                size: 22,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '+${_megaSkipSeconds}s',
                                style: AppText.headline.copyWith(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                  // 6d. Outro "Next Episode" pill — lets the user jump ahead near
                  // the end of the episode before the auto "Up next" card appears.
                  // Only when controls are hidden — the control bar already has a
                  // Next button, and this pill would overlap the bottom seek bar.
                  if (!_locked && !_upNext && !_controlsVisible)
                    _buildOutroNextButton(),

                  // 7. Up-next card (auto-advance countdown).
                  if (_upNext) _buildUpNextCard(),

                  // 8. In-room chat panel — slides in from the right when _chatOpen.
                  // Gated on an active room; collapsed when leaving.
                  if (_room.room != null && _chatOpen)
                    Positioned(
                      top: 0,
                      bottom: 0,
                      right: 0,
                      child: SafeArea(
                        left: false,
                        right: false,
                        child: RoomChatPanel(
                          controller: _room,
                          onClose: () {
                            setState(() => _chatOpen = false);
                            // Windows: closing chat removes its focused field;
                            // give the keys back to the player after.
                            DesktopFocusRepair.schedule();
                          },
                        ),
                      ),
                    ),

                  // 9. Cast remote panel — replaces the normal gesture + controls
                  // layer while a Chromecast session is active. Consumes all taps so
                  // the gesture layer underneath is inert during casting.
                  AnimatedBuilder(
                    animation: sl<CastController>(),
                    builder: (context, _) {
                      final castCtrl = sl<CastController>();
                      if (castCtrl.state != CastState.connected) {
                        return const SizedBox.shrink();
                      }
                      return Positioned.fill(
                        child: _CastRemotePanel(
                          deviceName: castCtrl.deviceName ?? 'TV',
                          showTitle: widget.showTitle,
                          cover: widget.cover,
                          loadError: castCtrl.loadError,
                          onBack: () => Navigator.of(context).maybePop(),
                          onStop: () => castCtrl.stop(),
                          onSources: _openSourceSheet,
                          onAudioSubs: () =>
                              _openAudioSubsSheet(castMode: true),
                        ),
                      );
                    },
                  ),
                ],
              ),
            );
            // Windows: the wheel changes volume over the video only (this
            // whole surface in the full player), with the volume HUD.
            return DesktopVideoWheel(
              enabled: _windowsDesktopUi,
              onStep: (step) => _desktopVolumeStep(step * 5.0),
              child: surface,
            );
          },
        ),
      ),
    );
    // Windows keyboard, mouse-button and media-key input for the player.
    final scaffold = DesktopPlayerInput(
      // The theater watch page manages its own cursor over the video; never
      // hide it over the side panel because the full player's bar timed out.
      hideCursor:
          !_controlsVisible && _presentation != PlayerPresentation.watchPage,
      seekSeconds: sl<PlaybackPrefs>().tvSeekSeconds,
      onPlayPause: () {
        _bumpControls();
        _c.togglePlay();
      },
      // Windows: every keyboard / mouse-button seek and volume change shows
      // the matching indicator (see _desktopSeek / _showDesktopVolume).
      onSeek: _desktopSeek,
      onVolume: _desktopVolumeStep,
      onMute: _desktopToggleMute,
      // Esc / mouse Back in the mini player restores the window first.
      onBack: () {
        if (_windowsDesktopUi && DesktopWindow.miniPlayer.value) {
          unawaited(DesktopWindow.exitMiniPlayer());
          return;
        }
        Navigator.of(context).maybePop();
      },
      // Windows: Ctrl+M mini player, Ctrl+T always on top (remappable).
      onMiniPlayer: _windowsDesktopUi ? _popOutToFloatingPlayer : null,
      // Windows: I turns picture-in-picture on / off.
      onPictureInPicture: _windowsDesktopUi ? _toggleDesktopPip : null,
      // Windows: T switches theatre mode on / off.
      onTheatre: _windowsDesktopUi ? _toggleDesktopTheatre : null,
      onAlwaysOnTop: _windowsDesktopUi ? _toggleAlwaysOnTop : null,
      // N / P and the media keys: next / previous episode. Always wired on
      // Windows: this widget is built outside the cubit's BlocBuilder, so a
      // build-time "has next / previous" check would go stale after an
      // episode change. playNext / playPrevious do nothing at either end.
      onNextEpisode: _windowsDesktopUi ? () => _c.playNext() : null,
      onPreviousEpisode: _windowsDesktopUi ? () => _c.playPrevious() : null,
      // S: skip the intro / ending / recap under the playhead.
      onSkip: _windowsDesktopUi ? _desktopSkip : null,
      // 0-9: jump to that tenth of the episode.
      onJumpToFraction: _windowsDesktopUi ? _c.jumpToFraction : null,
      // [ and ]: one speed step slower / faster.
      onSpeedStep: _windowsDesktopUi ? _desktopSpeedStep : null,
      // C: subtitles on / off; G / H: subtitle delay; , / .: frame step.
      onToggleSubtitles: _windowsDesktopUi ? _desktopToggleSubtitles : null,
      onSubtitleDelayStep: _windowsDesktopUi ? _desktopSubtitleDelay : null,
      onFrameStep: _windowsDesktopUi ? (dir) => _c.frameStep(dir) : null,
      // Media Stop key (while focused): close the player (player-10).
      onStop: _windowsDesktopUi ? _desktopMediaStop : null,
      // Windows: the wheel changes volume over the video only, handled by
      // DesktopVideoWheel / the watch page (player-13); phones keep it here.
      wheelVolume: !_windowsDesktopUi,
      child: tooltipScaffold,
    );
    // On TV: wrap with a PopScope so the first Back press hides the bar
    // (and only the second press pops the route). On phone this is unchanged.
    if (sl<AppMode>().isTv) {
      return PopScope(
        canPop: !_tvBarVisible,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _tvBarVisible) setState(() => _tvBarVisible = false);
        },
        child: scaffold,
      );
    }
    // Phone: guard the close with the user's Close-confirmation setting.
    // 'direct' pops straight through (canPop true); the other two are vetoed
    // and routed to _handleCloseRequest. This catches the back button, the
    // system/gesture back, and the cast-panel back — all of which maybePop().
    // Back goes from fullscreen to the watch page, then docks eligible
    // playback on the mobile app.
    return PopScope(
      canPop:
          !(_presentation == PlayerPresentation.fullscreen &&
              _watchPageEnabled) &&
          !_supportsMinimize &&
          sl<PlaybackPrefs>().closeConfirmation == 'direct',
      onPopInvokedWithResult: (didPop, _) {
        AppLogger.instance.log(
          '[player-route] pop didPop=$didPop loading=${_c.state.loadingSources} '
          'closeMode=${sl<PlaybackPrefs>().closeConfirmation} '
          'deadEnd=$_handlingDeadEnd',
        );
        if (didPop) return;
        if (_presentation == PlayerPresentation.fullscreen &&
            _watchPageEnabled) {
          _backToWatchPage();
          return;
        }
        // Windows theater page: see [_handlePlayerBack] for the order.
        if (_windowsDesktopUi &&
            _presentation == PlayerPresentation.watchPage) {
          _handleDesktopWatchBack();
          return;
        }
        final minimize = _minimizeAction;
        if (minimize != null) {
          // On the watch page Back plays the same morph as dragging down.
          if (_presentation == PlayerPresentation.watchPage) {
            _minimizeRequests.value++;
          } else {
            minimize();
          }
        } else {
          _handleCloseRequest();
        }
      },
      child: scaffold,
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// ─────────────────────────────────────────────────────────────────────────────
// Cast remote panel — shown full-screen while a Chromecast session is active.
// Hides the Video widget behind it and provides a seek bar + play/pause / ±10s
// / Stop casting controls bound to CastController's live position/duration.
// ─────────────────────────────────────────────────────────────────────────────

/// One static skeleton bar for the portrait loading shell.
class _ShellBar extends StatelessWidget {
  const _ShellBar({required this.width, required this.height, this.radius = 6});

  final double width;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: AppColors.surface2,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }
}

// ── Windows snapshot saving ────────────────────────────────────────────────

/// The user's Pictures folder (follows OneDrive / folder redirection), or
/// %USERPROFILE%\Pictures when the shell lookup fails.
Future<String> windowsPicturesDirectory() async {
  try {
    // FOLDERID_Pictures; the WindowsKnownFolder constants are not visible
    // through the package's conditional export when analysing (the analyser
    // sees the stub, whose getPath is non-null; the real one can be null).
    final Future<String?> Function(String) lookup =
        PathProviderWindows().getPath;
    final known = await lookup('{33E28130-4E1E-4676-835A-98395C3BC3BB}');
    if (known != null && known.isNotEmpty) return known;
  } catch (_) {}
  final home = Platform.environment['USERPROFILE'] ?? '';
  return pathlib.windows.join(home, 'Pictures');
}

/// File name for a snapshot taken at [now], for example
/// `Zangetsu 2026-11-17 14.03.22.png` (Windows file names forbid colons).
@visibleForTesting
String windowsSnapshotName(DateTime now) {
  String two(int v) => v.toString().padLeft(2, '0');
  return 'Zangetsu ${now.year}-${two(now.month)}-${two(now.day)} '
      '${two(now.hour)}.${two(now.minute)}.${two(now.second)}.png';
}

/// Writes [bytes] to `<picturesDir>\Zangetsu`, creating the folder, and never
/// overwrites: a second snapshot in the same second gets " (2)", " (3)"...
@visibleForTesting
Future<File> saveWindowsSnapshot(
  List<int> bytes, {
  required String picturesDir,
  DateTime? now,
}) async {
  final dir = Directory(pathlib.join(picturesDir, 'Zangetsu'));
  await dir.create(recursive: true);
  final name = windowsSnapshotName(now ?? DateTime.now());
  final stem = name.substring(0, name.length - '.png'.length);
  var file = File(pathlib.join(dir.path, name));
  for (var n = 2; await file.exists(); n++) {
    file = File(pathlib.join(dir.path, '$stem ($n).png'));
  }
  return file.writeAsBytes(bytes, flush: true);
}

/// "Screenshot saved" notice with a Show in folder action that selects the
/// file in Explorer. Falls back to the plain toast without a Scaffold.
@visibleForTesting
void showSnapshotSavedNotice(BuildContext context, String path) {
  const message = r'Screenshot saved to Pictures\Zangetsu';
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) {
    showAppToast(context, message);
    return;
  }
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        key: const ValueKey('snapshot-saved'),
        behavior: SnackBarBehavior.floating,
        width: 460,
        duration: const Duration(seconds: 6),
        content: const Text(message),
        action: SnackBarAction(
          label: 'Show in folder',
          onPressed: () => unawaited(revealInExplorer(path)),
        ),
      ),
    );
}
