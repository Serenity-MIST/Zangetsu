import 'dart:async';

import '../../core/models/video_source.dart';
import '../../core/playback/source_selection.dart';

/// A pause or a reached checkpoint must never erase a saved resume position.
bool shouldResetStremioResume({
  required bool playingThroughout,
  required Duration position,
  required Duration target,
}) =>
    playingThroughout &&
    target > Duration.zero &&
    position + const Duration(seconds: 8) < target;

/// Whether a Z-mode episode should be resolved through its progressive sweep.
/// A preferred local source, when available, should be opened first instead.
bool shouldUseProgressivePlayback({
  required bool progressiveAvailable,
  required bool hasLocalSource,
}) => progressiveAvailable && !hasLocalSource;

/// Retry only a failed local codec open, once, when the user has not already
/// chosen software decoding. Network playback and other local errors are left
/// to their existing recovery paths.
bool shouldRetryWithSoftwareDecoder({
  required bool isLocalFile,
  required bool alreadyRetried,
  required bool softwareDecoderSelected,
  required String error,
}) =>
    isLocalFile &&
    !alreadyRetried &&
    !softwareDecoderSelected &&
    error.toLowerCase().contains('codec');

bool isCurrentSoftwareDecoderRetry({
  required int retryGeneration,
  required int currentGeneration,
}) => retryGeneration == currentGeneration;

bool shouldInvalidateSoftwareDecoderRetry({
  required bool retryInProgress,
  required bool openingRetry,
}) => retryInProgress && !openingRetry;

/// Return a one-open `hwdec` override for a local software fallback, or null
/// when the player's normal decoder preference should remain untouched.
String? softwareDecoderOverride({
  required bool retryWithSoftware,
  required bool fallbackActive,
  required String preferredHwdec,
}) {
  if (retryWithSoftware) return 'no';
  if (fallbackActive) return preferredHwdec;
  return null;
}

/// Polls a provider's existing resolution session briefly for late mirrors.
/// Links already returned are retained and duplicate URLs are ignored.
Future<List<VideoSource>> collectLatePlaybackMirrors({
  required List<VideoSource> initial,
  required Future<({List<VideoSource> sources, bool done})> Function() poll,
  bool Function()? isStillCurrent,
  Duration maxWait = const Duration(seconds: 3),
  Duration pollInterval = const Duration(milliseconds: 300),
}) async {
  final sources = List<VideoSource>.of(initial);
  final seen = initial.map((source) => source.url).toSet();
  if (maxWait <= Duration.zero) return sources;

  final timer = Stopwatch()..start();
  while (timer.elapsed < maxWait) {
    if (isStillCurrent != null && !isStillCurrent()) return sources;
    final remaining = maxWait - timer.elapsed;
    ({List<VideoSource> sources, bool done}) result;
    try {
      result = await poll().timeout(remaining);
    } on TimeoutException {
      continue;
    } catch (_) {
      return sources;
    }

    for (final source in result.sources) {
      if (seen.add(source.url)) sources.add(source);
    }
    if (result.done) return sources;

    final pause = maxWait - timer.elapsed;
    if (pause > Duration.zero && pollInterval > Duration.zero) {
      await Future<void>.delayed(pollInterval < pause ? pollInterval : pause);
    }
  }
  return sources;
}

/// Selects an untried mirror without switching a known audio cut.
///
/// Unknown-cut links remain eligible when a provider doesn't label its audio;
/// a known opposite cut is never chosen as an automatic startup fallback.
/// Torrent and magnet links are eligible on every platform (Windows streams
/// them through its desktop torrent engine).
VideoSource? pickPlaybackFallback({
  required VideoSource failed,
  required List<VideoSource> sources,
  required Set<String> triedUrls,
  required String preferredQuality,
}) {
  final untried = sources
      .where((source) => !triedUrls.contains(source.url))
      .toList();
  if (untried.isEmpty) return null;

  final eligible = failed.kind == AudioKind.unknown
      ? untried
      : untried
            .where(
              (source) =>
                  source.kind == failed.kind ||
                  source.kind == AudioKind.unknown,
            )
            .toList();
  return pickDefault(
    eligible,
    prefer: failed.kind,
    preferQuality: preferredQuality,
  );
}

/// What the player should do when every online option has failed or stalled.
enum LocalFallbackAction {
  /// Stay on the error: the feature is off, already used, or not possible.
  none,

  /// Switch to the downloaded copy without asking.
  switchNow,

  /// Offer the downloaded copy and switch only if the viewer agrees.
  ask,
}

/// Decides whether to fall back to the downloaded copy of the episode.
///
/// [mode] is the saved setting: `'auto'`, `'ask'` or `'off'` (anything else is
/// treated as `'auto'`). The fallback only applies when the player is not
/// already on a local file, has not already tried it for this episode (so a
/// failing local file can never bounce back to the network and loop), and has
/// a way to look for the download.
LocalFallbackAction localFallbackAction({
  required String mode,
  required bool alreadyLocal,
  required bool alreadyTried,
  required bool hasFinder,
}) {
  if (alreadyLocal || alreadyTried || !hasFinder) {
    return LocalFallbackAction.none;
  }
  return switch (mode) {
    'off' => LocalFallbackAction.none,
    'ask' => LocalFallbackAction.ask,
    _ => LocalFallbackAction.switchNow,
  };
}

/// How far before a resume target a seek may land and still count as having
/// worked. Seeks in streams with sparse keyframes (an HLS-saved `.ts` can go
/// ten seconds between them) land on the keyframe before the target, so
/// demanding an exact landing makes the player seek again, land in the same
/// place, and replay the same few seconds over and over.
const Duration kResumeLandingSlack = Duration(seconds: 12);

/// True when playback is close enough to the resume [target] that seeking again
/// would only undo a good seek.
///
/// A position at or past the target always counts. Before it, the allowed gap
/// is [kResumeLandingSlack], but never more than half the target, so a mark of
/// a few seconds still gets a real seek rather than being ignored.
bool resumeSeekLanded({required Duration position, required Duration target}) {
  final half = target ~/ 2;
  final slack = half < kResumeLandingSlack ? half : kResumeLandingSlack;
  return position + slack >= target;
}

/// Whether an mpv subtitle track ([title], [language]) is the player's own copy
/// of one of the [saved] subtitles (label and language as they were passed to
/// `sub-add`). Both must match exactly, so a real embedded track, which has its
/// own language code, is never hidden by mistake.
bool isSavedSubCopy({
  required String? title,
  required String? language,
  required List<({String label, String lang})> saved,
}) {
  final t = (title ?? '').trim();
  final l = (language ?? '').trim();
  if (t.isEmpty || l.isEmpty) return false;
  return saved.any((s) => s.label.trim() == t && s.lang.trim() == l);
}

/// Windows: how much playing, non-buffering time a link that has opened may
/// spend with neither a picture nor sound before it counts as dead. Generous
/// on purpose: a healthy link shows its first frame within a second or two of
/// opening, and time spent buffering never counts.
const Duration kDesktopSilentOpenLimit = Duration(seconds: 20);

/// Windows: how long after an open the no-picture-no-sound watch keeps
/// looking. Past this the link is left alone, like any mid-playback stall.
const Duration kDesktopSilentWatchSpan = Duration(seconds: 90);

/// What the Windows no-picture-no-sound watch decided about one look at mpv.
enum DesktopSilentVerdict {
  /// Nothing decided yet; look again.
  keepWatching,

  /// A picture or sound came through: the link works, stop watching.
  healthy,

  /// Opened, playing and not buffering, yet silent and black for
  /// [kDesktopSilentOpenLimit]: fail over.
  dead,
}

/// One look at mpv, taken about once a second by the Windows
/// no-picture-no-sound watch.
class DesktopAvSample {
  /// Builds one look at the player.
  const DesktopAvSample({
    required this.opened,
    required this.videoOut,
    required this.audioOut,
    required this.playing,
    required this.buffering,
    required this.position,
  });

  /// The file has opened (its length is known or its clock has moved).
  final bool opened;

  /// mpv's video output has been configured with decoded frames; null when
  /// it could not be read (then the look counts for nothing).
  final bool? videoOut;

  /// mpv's audio output is running.
  final bool audioOut;

  /// Not paused (by the user or at the end).
  final bool playing;

  /// Buffering, waiting for the cache or seeking.
  final bool buffering;

  /// The playback position at the time of the look.
  final Duration position;
}

/// Windows: watches a freshly opened link for "no picture, no sound".
///
/// A link that decodes neither video nor audio (a stream whose tracks the
/// decoder cannot open, a separate-audio stream where only the subtitle
/// loaded, a resume seek that reports a position and then never produces a
/// frame) can show only subtitles on black, with no mpv error and a clock
/// that may or may not move. Silent time is counted only while the file has
/// opened, is playing and is not buffering, so normal slow buffering never
/// adds up. A picture or sound at any point ends the watch as healthy.
class DesktopSilentOpenWatch {
  /// Starts a watch that declares a link dead after [limit] of silent time.
  DesktopSilentOpenWatch({this.limit = kDesktopSilentOpenLimit});

  /// Silent time after which the link counts as dead.
  final Duration limit;

  Duration _silent = Duration.zero;
  Duration? _firstPos;
  Duration? _lastPos;
  DesktopSilentVerdict _verdict = DesktopSilentVerdict.keepWatching;

  /// Silent time counted so far.
  Duration get silentFor => _silent;

  /// Whether the clock moved while the link was being watched.
  bool get positionMoved =>
      _firstPos != null && _lastPos != null && _firstPos != _lastPos;

  /// Adds one look [s], taken [step] after the previous one, and returns
  /// the verdict. Once healthy or dead the verdict no longer changes.
  DesktopSilentVerdict add(DesktopAvSample s, Duration step) {
    if (_verdict != DesktopSilentVerdict.keepWatching) return _verdict;
    if (s.videoOut == true || s.audioOut) {
      return _verdict = DesktopSilentVerdict.healthy;
    }
    if (s.videoOut == null || !s.opened || !s.playing || s.buffering) {
      return _verdict;
    }
    _firstPos ??= s.position;
    _lastPos = s.position;
    _silent += step;
    if (_silent >= limit) _verdict = DesktopSilentVerdict.dead;
    return _verdict;
  }
}

/// Windows: how long the no-picture-no-sound watch waits after mpv only
/// LOGGED a "video host can't be reached" line (see
/// [isDesktopHostUnreachableError]) before it gives the link up, when no
/// picture or sound came through and mpv's demuxer cache did not grow
/// meanwhile (see [DesktopDeadHostWatch]). Any growth restarts the wait.
const Duration kDesktopDeadHostGrace = Duration(seconds: 5);

/// Windows: the wait after a logged "video host can't be reached" line when
/// mpv's demuxer cache cannot be read, so progress cannot be told apart from
/// a stall. Longer than [kDesktopDeadHostGrace], still shorter than the
/// never-started watchdog plus its safe second try.
const Duration kDesktopDeadHostSlowGrace = Duration(seconds: 15);

/// Windows: host errors that arrive this soon after a link was opened are
/// taken to belong to the link before it (mpv's log and error events of a
/// stopped link can still be on their way) and are ignored for the new one.
const Duration kDesktopHostErrorSettle = Duration(seconds: 2);

/// Windows: demuxer cache (in seconds) at or above which data from the video
/// host has clearly arrived, so a logged host error is about a side resource
/// and not a dead host.
const double kDesktopDeadHostCacheFloor = 1.0;

/// Windows: the dead-video-host state of the link being opened.
///
/// Holds whether the link is still awaiting its first picture or sound (no
/// resume saving meanwhile, see [shouldSaveDesktopResume]), when it was
/// opened (host errors in the first [settle] are the previous link's), and the
/// first "video host can't be reached" line mpv only logged for it. A logged
/// line gives the link up only after [grace] in which nothing decoded and the
/// demuxer cache did not grow ([slowGrace] when the cache cannot be read);
/// errors from mpv's error stream fail over at once (the caller's job).
class DesktopDeadHostWatch {
  /// A watch with the default settle window and graces.
  DesktopDeadHostWatch({
    this.settle = kDesktopHostErrorSettle,
    this.grace = kDesktopDeadHostGrace,
    this.slowGrace = kDesktopDeadHostSlowGrace,
  });

  /// Host errors this soon after [arm] are ignored.
  final Duration settle;

  /// Stall time after a logged host error that gives the link up.
  final Duration grace;

  /// The same, when the demuxer cache cannot be read.
  final Duration slowGrace;

  DateTime? _openedAt;
  bool _awaitingDecode = false;
  DateTime? _errorAt;
  String? _errorLine;
  DateTime? _progressAt;
  double? _lastCache;

  /// True while the watched link has not shown a picture or sound yet.
  bool get awaitingDecode => _awaitingDecode;

  /// The logged host error line being timed, if any.
  String? get loggedError => _errorLine;

  /// Whether a logged host error is being timed for this link.
  bool get hasLoggedError => _errorAt != null;

  /// Starts watching a link opened at [now]: awaiting decode, nothing logged.
  void arm(DateTime now) {
    _clearError();
    _openedAt = now;
    _awaitingDecode = true;
  }

  /// Stops watching (a link the watch does not cover, or a closed player).
  void disarm() {
    _clearError();
    _openedAt = null;
    _awaitingDecode = false;
  }

  /// A picture or sound came through (or the watch span ended undecided):
  /// resume saving goes on and host errors no longer count for this link.
  void decoded() {
    _awaitingDecode = false;
    _clearError();
  }

  /// Whether a host error seen at [at] can be about the watched link: the
  /// link awaits decode and the settle window after its open has passed.
  bool acceptsHostErrorAt(DateTime at) {
    final opened = _openedAt;
    return _awaitingDecode && opened != null && at.difference(opened) >= settle;
  }

  /// Records [line], a host error mpv only logged at [now], unless one is
  /// already being timed or [acceptsHostErrorAt] says no.
  void noteLoggedError(String line, DateTime now) {
    if (_errorAt != null || !acceptsHostErrorAt(now)) return;
    _errorAt = now;
    _errorLine = line.trim();
    _progressAt = now;
    _lastCache = null;
  }

  /// One look at [now] with mpv's demuxer cache [cacheSeconds] (null when it
  /// cannot be read). True when the logged host error should give the link
  /// up: still nothing decoded and mpv made no progress for the grace.
  bool loggedErrorIsDead({required DateTime now, double? cacheSeconds}) {
    final errorAt = _errorAt;
    if (!_awaitingDecode || errorAt == null) return false;
    if (cacheSeconds == null) return now.difference(errorAt) >= slowGrace;
    final last = _lastCache;
    _lastCache = cacheSeconds;
    if (cacheSeconds >= kDesktopDeadHostCacheFloor ||
        (last != null && cacheSeconds > last)) {
      _progressAt = now;
    }
    return now.difference(_progressAt ?? errorAt) >= grace;
  }

  void _clearError() {
    _errorAt = null;
    _errorLine = null;
    _progressAt = null;
    _lastCache = null;
  }
}

/// Windows: true when an mpv error or error log line [text] says the video
/// host itself could not be reached or refused the stream's pieces: a TCP
/// connection that failed (`Connection to tcp://... failed`), a Windows or
/// POSIX socket error code (-138 timed out, -10060 / -10061 / -10065, -110 /
/// -111 / -113), "connection refused", "host / network unreachable", "timed
/// out", a host name that could not be resolved, or an HTTP 403 / 404 answer.
///
/// Web addresses are removed before the text is checked, so a link whose path
/// happens to contain `404` or `timeout` never counts. Subtitle, audio-device
/// and filter messages are never classified here (see
/// `PlayerController.isHarmlessPlaybackError`, checked before this).
bool isDesktopHostUnreachableError(String text) {
  final url = RegExp(r'\b[a-z][a-z0-9+.-]*://\S+', caseSensitive: false);
  final plain = text.replaceAll(url, ' ');
  final pattern = RegExp(
    r'connection to\b.*\bfailed'
    r'|error number -(138|10060|10061|10065|110|111|113)\b'
    r'|connection refused'
    r'|(host|network) (is )?unreachable'
    r'|timed out'
    r'|failed to resolve hostname|could not resolve host'
    r'|\b(http error|server returned)\s*40[34]\b'
    r'|\b40[34] (forbidden|not found)\b',
    caseSensitive: false,
  );
  return pattern.hasMatch(plain);
}

/// Windows: whether an mpv error [error] means the link's video host is dead
/// for this viewer, so the player should move to the next link or source at
/// once (no safe second try on the same host). Only while the link is still
/// [awaitingDecode] (opened, watched, and no picture or sound decoded yet), and
/// never for local files, torrents or while [offline] (that has its own path).
bool shouldFailOverDesktopDeadHost({
  required bool isWindows,
  required bool awaitingDecode,
  required bool isLocalFile,
  required bool isTorrent,
  required bool offline,
  required String error,
}) =>
    isWindows &&
    awaitingDecode &&
    !isLocalFile &&
    !isTorrent &&
    !offline &&
    isDesktopHostUnreachableError(error);

/// Windows: whether the player may save resume progress now. A link that is
/// still [awaitingDecode] (no picture or sound has come through yet) never
/// saves: its clock can move on subtitles alone, and saving that would move
/// the viewer's real mark forward over video they never saw. Other platforms
/// always may.
bool shouldSaveDesktopResume({
  required bool isWindows,
  required bool awaitingDecode,
}) => !isWindows || !awaitingDecode;

/// The mpv `af` (audio filter) chain for the audio normalization setting
/// [normalize]. Windows libmpv is built without `dynaudnorm`, so there the
/// chain is always empty (no filter, no "isn't supported" error). Other
/// platforms get `dynaudnorm` when the setting is on, as before.
String mpvAudioFilterChain({required bool normalize, required bool isWindows}) =>
    normalize && !isWindows ? 'dynaudnorm' : '';

/// One app-log line describing a link that never produced a picture or sound:
/// the [why], the stream type, which request headers were sent (names only,
/// never values), the decoder asked for and the one mpv used, what mpv had
/// selected, and the last mpv error lines. No URL, so nothing private.
String describeSilentLink({
  required String why,
  required String streamType,
  required Iterable<String> headerNames,
  required String decoderPref,
  String? hwdecCurrent,
  String? videoCodec,
  String? audioCodec,
  String? vid,
  String? aid,
  required bool positionMoved,
  required Iterable<String> mpvErrors,
}) {
  final headers = headerNames.isEmpty ? 'none' : headerNames.join(',');
  final errors = mpvErrors.isEmpty ? 'none' : mpvErrors.join(' | ');
  return '[player] no picture or sound: $why · type=$streamType '
      'headers=$headers decoder=$decoderPref hwdec=${hwdecCurrent ?? '-'} '
      'vcodec=${videoCodec ?? '-'} acodec=${audioCodec ?? '-'} '
      'vid=${vid ?? '-'} aid=${aid ?? '-'} '
      'clock=${positionMoved ? 'moving' : 'stuck'} mpv errors: $errors';
}

/// Windows: the render size that briefly replaces [target] so media_kit
/// recreates its video texture after a monitor change (it only rebuilds the
/// texture when the size changes). Two pixels larger each way: far too small
/// to see, and the size goes straight back afterwards.
(int, int) monitorRefreshNudgeSize((int, int) target) =>
    (target.$1 + 2, target.$2 + 2);

/// Windows: frames mpv may drop in the moments after a monitor-change
/// refresh before the picture counts as still stuck.
const int kMonitorRefreshDropSlack = 15;

/// Windows fallback after the texture refresh for a monitor change: seek in
/// place when mpv kept dropping frames ([dropsAfter] minus [dropsBefore]
/// above [kMonitorRefreshDropSlack]) while playing and not buffering, which
/// means its video output is still not presenting. Unknown counts (null)
/// never seek, so a refresh that worked stays invisible.
bool shouldSeekAfterMonitorRefresh({
  required int? dropsBefore,
  required int? dropsAfter,
  required bool playing,
  required bool buffering,
}) {
  if (!playing || buffering) return false;
  if (dropsBefore == null || dropsAfter == null) return false;
  return dropsAfter - dropsBefore > kMonitorRefreshDropSlack;
}
