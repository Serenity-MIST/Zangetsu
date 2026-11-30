import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'desktop_player_hud.dart';
import 'desktop_watch_page.dart';
import 'watch_page_info.dart';

/// Portrait watch page: the stable video surface on top, episode info below.
///
/// Owns NO playback decisions. Everything arrives as immutable data plus
/// callbacks; position ticks rebuild only the seek row, never the info below.
class PlayerWatchPage extends StatefulWidget {
  const PlayerWatchPage({
    super.key,
    required this.video,
    this.skipOverlay,
    this.edgeToEdge = false,
    required this.header,
    this.coverHeaders,
    this.loading = false,
    this.loadingStatus,
    this.bufferingStream,
    this.initialBuffering = false,
    this.firstFrameStream,
    this.initialFirstFrame = 0,
    this.ambientFrameStream,
    this.ambientEnabled = true,
    required this.positionStream,
    required this.durationStream,
    required this.playingStream,
    required this.initialPlaying,
    required this.initialPosition,
    required this.initialDuration,
    required this.hasPrevious,
    this.nextThumb,
    this.nextLabel,
    this.nextTitle,
    required this.autoplay,
    required this.episodes,
    this.seasons,
    this.selectedSeason,
    this.onSelectSeason,
    this.serverName,
    this.coverUrl,
    required this.onTogglePlay,
    required this.onSeek,
    this.loadingOverlay,
    this.previewSource,
    this.onSeekBy,
    this.doubleTapSeconds = 10,
    this.onHoldSpeedChanged,
    required this.onPrevious,
    required this.onNext,
    required this.onFullscreen,
    this.onMinimize,
    this.startMinimized = false,
    this.minimizeRequests,
    required this.onBack,
    required this.onServer,
    required this.onAudio,
    required this.onSubtitles,
    required this.onMore,
    required this.onOpenEpisode,
    this.onSetWatched,
    this.onPlayMirror,
    this.downloadButton,
    this.isEpisodeWatched,
    required this.onComments,
    required this.onAutoplayChanged,
    this.isMovie = false,
    this.onShowPage,
    this.onTitleTap,
    this.showTitle,
    this.episodeProgress,
    this.skipButtonFor,
    this.seekBar,
    this.onContextMenu,
    this.onWheelVolume,
    this.hud,
    this.volumeStream,
    this.initialVolume = 100,
    this.onVolumeChanged,
    this.onToggleMute,
    this.rateStream,
    this.initialRate = 1,
    this.onSpeed,
    this.onFullScreen,
    this.onMiniPlayer,
    this.onPictureInPicture,
    this.onInfo,
    this.infoOpen = false,
    this.infoPanel,
  });

  /// Windows only: shows / hides the playback stats panel ("stats for
  /// nerds"), the same toggle as the theatre player's top bar. Null hides
  /// the button (no stats fields picked in Settings).
  final VoidCallback? onInfo;

  /// Windows only: whether the playback stats panel is showing; tints the
  /// stats button like the theatre one.
  final bool infoOpen;

  /// Windows only: the playback stats panel, built by the player, drawn at
  /// the top left of the video. Null draws nothing.
  final Widget? infoPanel;

  /// Windows only: full screen on / off (the window fills the monitor with
  /// the theatre layout; leaving it comes back here). Null hides the button.
  final VoidCallback? onFullScreen;

  /// Windows only: pops the video into the small floating mini player.
  /// Null hides the button.
  final VoidCallback? onMiniPlayer;

  /// Windows only: turns the app window into the picture-in-picture video
  /// that floats above other apps. Null hides the button.
  final VoidCallback? onPictureInPicture;

  /// Windows only: the full player's seek bar (buffered range, skip marks,
  /// hover time), built by the player so it seeks through the cubit. Null
  /// keeps the theater page's plain slider.
  final Widget? seekBar;

  /// Windows only: right-click on the video opens the player's context menu
  /// at this global position.
  final ValueChanged<Offset>? onContextMenu;

  /// Windows only: mouse wheel over the video (+1 up, -1 down) changes the
  /// volume. Null leaves the wheel to scroll the page.
  final ValueChanged<int>? onWheelVolume;

  /// Windows only: volume / seek feedback for keyboard and wheel input,
  /// driven by the player.
  final ValueListenable<DesktopHudEvent?>? hud;

  /// Windows only: live volume (0..100) for the compact volume button.
  final Stream<double>? volumeStream;
  final double initialVolume;

  /// Windows only: the volume slider and mute button. Null hides them.
  final ValueChanged<double>? onVolumeChanged;
  final VoidCallback? onToggleMute;

  /// Windows only: playback speed for the speed button label.
  final Stream<double>? rateStream;
  final double initialRate;

  /// Windows only: opens the speed picker. Null hides the speed button.
  final VoidCallback? onSpeed;

  /// Windows only: the full player's Skip / Skip Recap button for a position,
  /// or null outside a skip interval (or with the setting off), so the
  /// theater page honours Settings â†’ Skip intro button too.
  final Widget? Function(Duration position)? skipButtonFor;

  /// Windows only: jumps straight to the show's detail page. Null hides it.
  final VoidCallback? onShowPage;

  /// Windows only: clicking the episode title / show line under the video.
  /// The player opens the show's detail page and moves the video into the
  /// floating mini player. Null keeps the title plain, unclickable text.
  final VoidCallback? onTitleTap;

  /// Windows only: the show name on the "Show page" header button.
  final String? showTitle;

  /// Windows only: saved watch progress (0..1) for an episode index, or null
  /// when there is none. Drives the progress bar on the desktop rows.
  final double? Function(int index)? episodeProgress;

  /// Uses movie wording while retaining the playable rows and their actions.
  final bool isMovie;

  /// The one video surface, built by the parent. This page only sizes it.
  final Widget video;
  final Widget Function(bool controlsVisible)? skipOverlay;
  final bool edgeToEdge;
  final WatchPageHeader header;
  final Map<String, String>? coverHeaders;

  /// A resolve is in flight (episode switch or first load). The page stays â€”
  /// the spinner sits on the mini player instead of a black loader screen.
  final bool loading;
  final String? loadingStatus;
  final Stream<bool>? bufferingStream;
  final bool initialBuffering;

  /// First-frame signal (player width; null = latch off). While no frame has
  /// decoded, the startup artwork takes the place of transport controls.
  final Stream<int?>? firstFrameStream;
  final int initialFirstFrame;

  /// Live video frame for the ambient glow (drawn by the theater page). Null
  /// stream = still art only.
  final Stream<Uint8List?>? ambientFrameStream;

  /// Off hides the glow entirely (also skips the cover-art sample below) â€”
  /// the "Ambient player screen" setting.
  final bool ambientEnabled;
  final Stream<Duration> positionStream;
  final Stream<Duration?> durationStream;
  final Stream<bool> playingStream;
  final bool initialPlaying;

  /// Last known values at handoff. The streams below don't replay, so without
  /// these a layout switch reads 00:00 until the next tick â€” or forever when
  /// paused.
  final Duration initialPosition;
  final Duration initialDuration;

  final bool hasPrevious;
  final String? nextThumb;
  final String? nextLabel;
  final String? nextTitle;
  final bool autoplay;
  final List<WatchPageEpisode> episodes;

  /// Season chips above the list (detail-screen parity). Null/<=1 season
  /// hides the row; tapping filters the list in place, identity intact.
  final List<int>? seasons;
  final int? selectedSeason;
  final ValueChanged<int?>? onSelectSeason;

  final String? serverName;
  final String? coverUrl;

  final VoidCallback onTogglePlay;
  final ValueChanged<Duration> onSeek;

  /// Startup loader (backdrop, logo, status) drawn over the video until its
  /// first frame lands.
  final Widget? loadingOverlay;

  /// Where scrub-preview frames come from; null when this source can't be
  /// previewed (TV, iOS, no url).
  final ({String uri, Map<String, String>? headers, bool local})? Function()?
  previewSource;
  final ValueChanged<Duration>? onSeekBy;
  final int doubleTapSeconds;
  final ValueChanged<bool>? onHoldSpeedChanged;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final VoidCallback onFullscreen;
  final VoidCallback? onMinimize;

  /// Opens already sitting in the mini player's spot and animates to full
  /// size, as when the mini player is tapped open.
  final bool startMinimized;

  /// Notifies when something outside (system back) wants the page to
  /// minimize with the same morph as the back chevron.
  final Listenable? minimizeRequests;
  final VoidCallback onBack;
  final VoidCallback onServer;
  final VoidCallback onAudio;
  final VoidCallback onSubtitles;
  final VoidCallback onMore;
  final ValueChanged<int> onOpenEpisode;
  final void Function(int, bool)? onSetWatched;
  final ValueChanged<int>? onPlayMirror;
  final Widget Function(WatchPageEpisode)? downloadButton;
  final bool Function(int)? isEpisodeWatched;
  final VoidCallback onComments;
  final ValueChanged<bool> onAutoplayChanged;

  @override
  @override
  // The Windows app only has the theater layout; the portrait phone page
  // that other platforms got here has been removed.
  State<PlayerWatchPage> createState() => DesktopWatchPageState();
}
/// Shared portrait control so resolving and playing use the same chrome.
class WatchPlayerButton extends StatelessWidget {
  const WatchPlayerButton({
    super.key,
    required this.icon,
    required this.label,
    required this.size,
    required this.iconSize,
    required this.onTap,
    this.busy = false,
  });

  final IconData icon;
  final String label;
  final double size;
  final double iconSize;
  final VoidCallback? onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: label,
      button: !busy,
      enabled: onTap != null && !busy,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: AbsorbPointer(
          absorbing: busy,
          child: InkWell(
            onTap: busy ? null : onTap,
            child: SizedBox.square(
              dimension: size < 48 ? 48 : size,
              child: Center(
                child: Container(
                  width: size,
                  height: size,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.5),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.14),
                    ),
                  ),
                  child: Center(
                    child: busy
                        ? const SizedBox.square(
                            dimension: 24,
                            child: CircularProgressIndicator(
                              color: Colors.white,
                              strokeWidth: 2.5,
                            ),
                          )
                        : Icon(
                            icon,
                            size: iconSize,
                            color: onTap != null
                                ? Colors.white
                                : Colors.white30,
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
