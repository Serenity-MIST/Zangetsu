import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';

import 'dash_manifest.dart';

/// Windows only: saves one DASH (`.mpd`) stream as a single MP4 file.
///
/// The app has its own HLS segment downloader but none for DASH, so DASH
/// links (MovieBox "DASH" servers) used to be skipped. The bundled ffmpeg
/// (the same engine the audio merge uses) already reads DASH: it is told
/// which video rendition (the height the viewer picked) and which audio
/// rendition to keep, and copies them into one file without re-encoding.
///
/// ffmpeg copying a DASH stream cannot carry on from a half-saved file, so a
/// stream is never resumed mid-way. Instead, a stream with separate video
/// and audio is saved in two parts (video, then audio) that are joined at
/// the end, and a finished part is kept across a network drop, a pause, a
/// Retry and an app restart, so only the missing part is fetched again. A
/// run that ended because of the network is started again (after the
/// network is back) up to [networkRetries] times before the save fails, and
/// time spent offline never counts as a stall.
class DesktopDashDownloader {
  DesktopDashDownloader({
    String? executablePath,
    Dio? dio,
    this.networkDown,
    this.waitForNetwork,
    this.stallLimit = defaultStallLimit,
  }) : executablePath =
           executablePath ??
           '${File(Platform.resolvedExecutable).parent.path}/engines/ffmpeg/ffmpeg.exe',
       _dio = dio;

  /// Path to ffmpeg.exe (bundled beside the app in production).
  final String executablePath;
  final Dio? _dio;

  /// True while the app knows the network is down. Optional.
  final bool Function()? networkDown;

  /// Completes when the network is back (at once when it is up). Optional.
  final Future<void> Function()? waitForNetwork;

  /// True only on Windows with the bundled engine present.
  bool get available => Platform.isWindows && File(executablePath).existsSync();

  /// When the saved time and size stop growing for this long, the transfer
  /// is stuck (repeated progress lines with the same values do not count).
  static const Duration defaultStallLimit = Duration(minutes: 2);

  /// See [defaultStallLimit]. Only time with the network up counts.
  final Duration stallLimit;

  /// How many times a run that the network ended is started again.
  static const int networkRetries = 5;

  /// Downloads [url] into [outputPath] (MP4). [quality] is the picked label
  /// ("720p", or "best"); an episode without that height gets the nearest
  /// lower one. Returns null on success, 'canceled' when [canceled] stopped
  /// it, or a short plain-text reason (never a signed URL) on failure.
  Future<String?> download({
    required String url,
    required Map<String, String> headers,
    required String outputPath,
    required String quality,
    String? audioLanguage,
    required bool Function() canceled,
    required void Function(double progress) onProgress,
  }) async {
    if (!available) return 'The bundled download engine is unavailable';
    if (canceled()) return 'canceled';
    // Read the manifest first: it names the renditions and their order,
    // which is how the picked height becomes an ffmpeg stream number.
    var manifest = await fetchDashManifest(url, headers, dio: _dio);
    // Offline when the manifest was asked for: wait for the network once
    // and ask again, instead of calling the stream unreadable.
    if (manifest == null && networkDown?.call() == true) {
      await _untilOnline(canceled);
      if (canceled()) return 'canceled';
      manifest = await fetchDashManifest(url, headers, dio: _dio);
    }
    if (canceled()) return 'canceled';
    if (manifest == null) return 'The stream manifest could not be read';
    final videoIndex = manifest.videoIndexFor(dashWantedHeight(quality));
    if (videoIndex == null) return 'The stream lists no video';
    // Audio language is a hard rule for a batch (same as the Windows HLS
    // path): a stream without the asked language fails with the same fixed
    // message, so the manager tries the next mirror instead of saving
    // another language.
    if (manifest.audioLanguageMissing(audioLanguage)) {
      return 'The selected audio language '
          '(${audioLanguage!.trim().toLowerCase()}) is unavailable in this stream';
    }
    final audioIndex = manifest.audioIndexFor(audioLanguage);
    if (audioIndex == null) {
      // The video carries its own sound: one copy, nothing to keep between
      // runs.
      return _withNetworkRetries(
        canceled,
        () => _runOnce(
          inputs: _networkInput(url, headers, '0:v:$videoIndex'),
          outputPath: outputPath,
          total: manifest!.duration,
          canceled: canceled,
          onProgress: onProgress,
        ),
      );
    }
    return _downloadInParts(
      url: url,
      headers: headers,
      outputPath: outputPath,
      manifest: manifest,
      videoIndex: videoIndex,
      audioIndex: audioIndex,
      canceled: canceled,
      onProgress: onProgress,
    );
  }

  /// Runs [once] again after the network comes back, while it ends because
  /// of the network, up to [networkRetries] times.
  Future<String?> _withNetworkRetries(
    bool Function() canceled,
    Future<({String? result, bool network})> Function() once,
  ) async {
    for (var attempt = 0; ; attempt++) {
      final run = await once();
      if (!run.network || attempt >= networkRetries || canceled()) {
        return run.result;
      }
      // The network ended this run: wait for it, then go again.
      await _untilOnline(canceled);
      if (canceled()) return 'canceled';
    }
  }

  /// Saves the video and the audio of a stream one after the other, each to
  /// its own file, then joins them (a local copy, no network).
  ///
  /// A stream saved whole stays on disk ([videoPartOf] / [audioPartOf]) with
  /// a note of which renditions it holds ([partsNoteOf]). A run the network
  /// ended, a pause, a Retry or an app restart therefore only fetches what
  /// is still missing instead of the whole episode again. Parts saved for
  /// other renditions (another quality or mirror) are thrown away first.
  Future<String?> _downloadInParts({
    required String url,
    required Map<String, String> headers,
    required String outputPath,
    required DashManifest manifest,
    required int videoIndex,
    required int audioIndex,
    required bool Function() canceled,
    required void Function(double progress) onProgress,
  }) async {
    final note = partsNote(manifest, videoIndex, audioIndex);
    final notePath = partsNoteOf(outputPath);
    final saved = await _readQuietly(notePath);
    if (saved != note) {
      await discardLeftovers(outputPath);
      try {
        await File(notePath).writeAsString(note, flush: true);
      } catch (_) {
        // Without the note the parts are simply not reused next time.
      }
    }
    final videoPath = videoPartOf(outputPath);
    final audioPath = audioPartOf(outputPath);
    final share = videoShare(manifest, videoIndex, audioIndex);
    void scaled(double base, double part, double p) {
      if (p >= 1) return; // a part done is not the episode done
      onProgress((base + p * part).clamp(0.0, 0.99));
    }

    final result = await _withNetworkRetries(canceled, () async {
      if (!await _exists(videoPath)) {
        final run = await _runOnce(
          inputs: _networkInput(url, headers, '0:v:$videoIndex'),
          outputPath: videoPath,
          total: manifest.duration,
          canceled: canceled,
          onProgress: (p) => scaled(0, share, p),
        );
        if (run.result != null) return run;
      }
      onProgress(share.clamp(0.0, 0.99));
      if (!await _exists(audioPath)) {
        final run = await _runOnce(
          inputs: _networkInput(url, headers, '0:a:$audioIndex'),
          outputPath: audioPath,
          total: manifest.duration,
          canceled: canceled,
          onProgress: (p) => scaled(share, 0.99 - share, p),
        );
        if (run.result != null) return run;
      }
      return (result: null, network: false);
    });
    // Unfinished (a pause, a cancel or a failure): the finished part stays
    // for the next attempt; the manager removes it on cancel or delete.
    if (result != null) return result;
    if (canceled()) return 'canceled';
    onProgress(0.99);
    final join = await _runOnce(
      inputs: [
        '-i',
        videoPath,
        '-i',
        audioPath,
        '-map',
        '0:v:0',
        '-map',
        '1:a:0',
      ],
      outputPath: outputPath,
      total: manifest.duration,
      canceled: canceled,
      onProgress: (_) {},
    );
    if (join.result == 'canceled') return 'canceled';
    // Joined, or the parts cannot be joined: either way they are done with
    // (bad parts must not be reused by a Retry).
    await discardLeftovers(outputPath);
    if (join.result != null) return join.result;
    onProgress(1);
    return null;
  }

  /// Where the finished video of a parted save to [outputPath] is kept.
  static String videoPartOf(String outputPath) => '$outputPath.dash-video';

  /// Where the finished audio of a parted save to [outputPath] is kept.
  static String audioPartOf(String outputPath) => '$outputPath.dash-audio';

  /// The note beside the parts naming the renditions they hold.
  static String partsNoteOf(String outputPath) => '$outputPath.dash.json';

  /// The note for [manifest]'s video [videoIndex] and audio [audioIndex]:
  /// rendition ids, heights, bit rates and the programme length (never the
  /// link, which can carry a signed token). Parts are only reused when a
  /// later attempt writes the same note.
  static String partsNote(
    DashManifest manifest,
    int videoIndex,
    int audioIndex,
  ) {
    final video = manifest.videos[videoIndex];
    final audio = manifest.audios[audioIndex];
    return jsonEncode({
      'v': 1,
      'video': [video.id, video.height, video.bandwidth],
      'audio': [audio.id, audio.language, audio.bandwidth],
      'durationMs': manifest.duration?.inMilliseconds,
    });
  }

  /// Share of the progress bar the video part takes: its bit rate against
  /// both, or most of it when the manifest does not say.
  static double videoShare(
    DashManifest manifest,
    int videoIndex,
    int audioIndex,
  ) {
    final v = manifest.videos[videoIndex].bandwidth ?? 0;
    final a = manifest.audios[audioIndex].bandwidth ?? 0;
    if (v <= 0 || a <= 0) return 0.85;
    return (v / (v + a)).clamp(0.5, 0.95);
  }

  /// True when a parted save to [outputPath] has a finished part to reuse.
  static Future<bool> hasProgress(String outputPath) async =>
      await _exists(partsNoteOf(outputPath)) &&
      (await _exists(videoPartOf(outputPath)) ||
          await _exists(audioPartOf(outputPath)));

  /// Removes every leftover of a save to [outputPath]: finished parts, their
  /// note and half-written files. The finished episode is never touched.
  static Future<void> discardLeftovers(String outputPath) async {
    for (final path in [
      '$outputPath.part',
      videoPartOf(outputPath),
      '${videoPartOf(outputPath)}.part',
      audioPartOf(outputPath),
      '${audioPartOf(outputPath)}.part',
      partsNoteOf(outputPath),
    ]) {
      await _deleteQuietly(path);
    }
  }

  /// ffmpeg input arguments to read [map] (`0:v:<n>` or `0:a:<n>`) of the
  /// DASH stream at [url] with the player's [headers].
  static List<String> _networkInput(
    String url,
    Map<String, String> headers,
    String map,
  ) => [
    // Same headers the player sends (Referer, cookies, user agent);
    // ffmpeg's DASH reader passes them on to every segment request.
    if (headers.isNotEmpty) ...['-headers', _headerBlock(headers)],
    // Give up on a dead connection instead of waiting forever. Two
    // minutes, so a Wi-Fi extender restarting does not end the run.
    '-rw_timeout',
    '120000000',
    '-i',
    url,
    '-map',
    map,
  ];

  /// One ffmpeg run copying [inputs] (input and `-map` arguments) into
  /// [outputPath]. `network` is true when the run most likely ended because
  /// the connection did (a stall, or a failed exit while the network was
  /// down at some point during the run).
  Future<({String? result, bool network})> _runOnce({
    required List<String> inputs,
    required String outputPath,
    required Duration? total,
    required bool Function() canceled,
    required void Function(double progress) onProgress,
  }) async {
    // Written beside the final name and renamed at the end, so a half
    // download never looks like a finished episode.
    final partial = '$outputPath.part';
    Process? process;
    Timer? monitor;
    var interrupted = false;
    var stalled = false;
    var sawOffline = false;
    var lastTick = DateTime.now();
    // Furthest output time and size ffmpeg has reported. ffmpeg prints a
    // progress block about every half second even while nothing arrives,
    // so only a value that GROWS counts as "data is still coming".
    var lastOutUs = -1;
    var lastSize = -1;
    try {
      await _deleteQuietly(partial);
      process = await Process.start(executablePath, [
        '-nostdin',
        '-hide_banner',
        '-loglevel',
        'error',
        '-y',
        ...inputs,
        '-c',
        'copy',
        // Moves the index to the front so the saved file seeks at once.
        '-movflags',
        '+faststart',
        '-progress',
        'pipe:1',
        '-nostats',
        '-f',
        'mp4',
        partial,
      ], runInShell: false);
      final child = process;
      // Completes when ffmpeg's progress output ends. Set up here, before
      // the output can finish: `asFuture()` asked for AFTER the output had
      // already ended (ffmpeg closes it just before it exits) never
      // completes, which left a finished episode stuck at 99% as a .part.
      final progressDone = Completer<void>();
      // ffmpeg's progress block: "out_time_us=12345678" per update.
      child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            (line) {
              // Saved bytes growing also proves the transfer is alive (the
              // time can sit still briefly while a large fragment lands).
              if (line.startsWith('total_size=')) {
                final size = int.tryParse(line.substring('total_size='.length));
                if (size != null && size > lastSize) {
                  lastSize = size;
                  lastTick = DateTime.now();
                }
                return;
              }
              if (!line.startsWith('out_time_us=')) return;
              final us = int.tryParse(line.substring('out_time_us='.length));
              if (us == null || us < 0) return;
              // A repeated time (the same block printed again) is no progress.
              if (us <= lastOutUs) return;
              lastOutUs = us;
              lastTick = DateTime.now();
              if (total == null) return;
              final f = us / total.inMicroseconds;
              onProgress(f.clamp(0.0, 0.99));
            },
            onDone: () {
              if (!progressDone.isCompleted) progressDone.complete();
            },
            // A broken pipe only ends the progress, never the download.
            onError: (Object _) {
              if (!progressDone.isCompleted) progressDone.complete();
            },
            cancelOnError: true,
          );
      final stderr = child.stderr.drain<void>();
      monitor = Timer.periodic(const Duration(milliseconds: 200), (_) {
        interrupted = interrupted || canceled();
        // Offline time is not a stall: the clock restarts while it lasts.
        if (networkDown?.call() == true) {
          sawOffline = true;
          lastTick = DateTime.now();
        }
        stalled = DateTime.now().difference(lastTick) > stallLimit;
        if (interrupted || stalled) child.kill();
      });
      final exit = await child.exitCode;
      // ffmpeg has exited, so its output is closed or about to be; the
      // short timeout only guards a pipe that never reports its end.
      await progressDone.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {},
      );
      await stderr
          .timeout(const Duration(seconds: 5), onTimeout: () {})
          .catchError((_) {});
      if (interrupted || canceled()) {
        await _deleteQuietly(partial);
        return (result: 'canceled', network: false);
      }
      if (stalled) {
        await _deleteQuietly(partial);
        return (result: 'The download stopped receiving data', network: true);
      }
      final file = File(partial);
      if (exit != 0 ||
          !await file.exists() ||
          await file.length() == 0 ||
          !savedWhole(lastOutUs, total)) {
        // ffmpeg's DASH reader skips fragments it cannot open and still
        // exits 0, so a short file is a failed save too: the manager then
        // tries the next mirror or offers Retry instead of keeping a gap.
        await _deleteQuietly(partial);
        return (
          result: 'This DASH stream could not be saved',
          network: sawOffline || networkDown?.call() == true,
        );
      }
      await _deleteQuietly(outputPath);
      await file.rename(outputPath);
      onProgress(1);
      return (result: null, network: false);
    } catch (_) {
      await _deleteQuietly(partial);
      return (result: 'The download engine could not finish', network: false);
    } finally {
      monitor?.cancel();
      process?.kill();
    }
  }

  /// Waits for [waitForNetwork], waking every quarter second for a cancel.
  Future<void> _untilOnline(bool Function() canceled) async {
    final wait = waitForNetwork;
    if (wait == null) return;
    var settled = false;
    final gate = wait()
        .catchError((Object _) {})
        .whenComplete(() => settled = true);
    while (!settled && !canceled()) {
      await Future.any([
        gate,
        Future<void>.delayed(const Duration(milliseconds: 250)),
      ]);
    }
  }

  /// Share of the episode length a save must reach to count as whole. A
  /// little under 100% because the manifest length and the last fragment's
  /// end time rarely agree to the frame.
  static const double wholeShare = 0.97;

  /// True when the furthest output time ffmpeg reported ([outUs], in
  /// microseconds; -1 when none came) covers at least [wholeShare] of the
  /// manifest's [total] length. Unknown length cannot be checked, so it
  /// passes (exit code and file size still guard it).
  static bool savedWhole(int outUs, Duration? total) {
    if (total == null || total.inMicroseconds <= 0) return true;
    return outUs >= total.inMicroseconds * wholeShare;
  }

  /// Headers as ffmpeg wants them: one "Name: value" per line, CRLF ended.
  static String _headerBlock(Map<String, String> headers) => headers.entries
      .where((e) => e.key.trim().isNotEmpty)
      // A stray line break inside a value would start a fake header.
      .map(
        (e) =>
            '${e.key.trim()}: ${e.value.replaceAll(RegExp(r'[\r\n]'), '')}\r\n',
      )
      .join();

  /// True when a non-empty file is at [path]; false on any error.
  static Future<bool> _exists(String path) async {
    try {
      final f = File(path);
      return await f.exists() && await f.length() > 0;
    } catch (_) {
      return false;
    }
  }

  /// The text of the file at [path], or null when it cannot be read.
  static Future<String?> _readQuietly(String path) async {
    try {
      final f = File(path);
      return await f.exists() ? await f.readAsString() : null;
    } catch (_) {
      return null;
    }
  }

  /// Deletes the file at [path], ignoring any error.
  static Future<void> _deleteQuietly(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}
