import 'dart:async';
import 'dart:io';

import 'package:hive/hive.dart';

import '../logging/app_logger.dart';
import 'download_record.dart';
import 'subtitle_sidecars.dart';

/// What one attempt to fetch the missing subtitles of a downloaded episode
/// ended with.
enum SubtitleBackfillOutcome {
  /// New subtitle files were saved beside the video.
  saved,

  /// The episode already had usable subtitles; nothing was fetched.
  alreadyHas,

  /// The source answered, but offered no subtitle for this episode.
  noneOffered,

  /// The source could not be reached, or every subtitle request failed.
  /// Worth trying again later.
  failed,

  /// Not something a backfill can handle (still downloading, a torrent, a
  /// record without its source link, offline, ...). Nothing was tried.
  skipped,
}

/// The result of [SubtitleBackfillOutcome] plus the subtitles the episode now
/// has (the new ones for [SubtitleBackfillOutcome.saved], the existing ones
/// for [SubtitleBackfillOutcome.alreadyHas], empty otherwise).
class SubtitleBackfillResult {
  /// Creates a result; [subtitles] defaults to none.
  const SubtitleBackfillResult(
    this.outcome, {
    this.subtitles = const [],
    this.reason,
  });

  /// How the attempt ended.
  final SubtitleBackfillOutcome outcome;

  /// The episode's subtitle files after the attempt (see the class doc).
  final List<OfflineSubtitle> subtitles;

  /// A short English reason for the log; never shown to the viewer.
  final String? reason;
}

/// True when [rec] is a finished download whose subtitles can be fetched again
/// from the source it was downloaded from.
///
/// The record must still know that source: its own episode link (not a
/// `file://` placeholder rebuilt from a folder's metadata) and source id.
/// Torrents, recovered-from-disk files and Android `content://` files are left
/// alone. This says nothing about whether subtitles are missing; see
/// [usableSubtitlesFor] for that.
bool subtitleBackfillEligible(DownloadRecord rec) {
  if (rec.status != DownloadStatus.done) return false;
  if (rec.isTorrent || rec.recoveredFromDisk) return false;
  final path = rec.filePath;
  if (path == null || path.isEmpty) return false;
  if (path.startsWith('content://')) return false;
  final url = rec.episodeUrl.trim();
  if (url.isEmpty || rec.sourceId.trim().isEmpty) return false;
  if (Uri.tryParse(url)?.scheme == 'file') return false;
  return true;
}

/// Remembers, per downloaded episode, the last subtitle backfill that found
/// nothing, so the background sweep does not ask the same source again and
/// again.
///
/// A source that answered with no subtitles waits [noneOfferedWait] (about a
/// day). A failure (network, source down, every request refused) waits
/// [failureWait], doubling with each failure in a row up to [noneOfferedWait].
/// An entry belongs to one download attempt: a re-downloaded episode (new
/// storage key) starts fresh. Persisted in a small Hive box when one is given,
/// so the waits survive a restart; memory only otherwise (tests).
class SubtitleBackfillLedger {
  /// Creates a ledger backed by [box] when given.
  SubtitleBackfillLedger({
    Box<Map>? box,
    this.noneOfferedWait = const Duration(hours: 24),
    this.failureWait = const Duration(hours: 1),
  }) : _box = box;

  /// Hive box name used by the app.
  static const String boxName = 'subtitle_backfill';

  final Box<Map>? _box;
  final Map<String, Map> _memory = {};

  /// How long an episode whose source offered no subtitles is left alone.
  final Duration noneOfferedWait;

  /// First wait after a failed attempt; doubles per failure in a row.
  final Duration failureWait;

  /// The stored entry of [rec], or null when none belongs to its current
  /// download attempt.
  Map? _entry(DownloadRecord rec) {
    final raw = _memory[rec.id] ?? _box?.get(rec.id);
    if (raw == null || raw['key'] != rec.storageKey) return null;
    return raw;
  }

  /// True when the sweep may try [rec] at [now].
  bool due(DownloadRecord rec, DateTime now) {
    final entry = _entry(rec);
    if (entry == null) return true;
    final at = entry['at'];
    if (at is! int) return true;
    final last = DateTime.fromMillisecondsSinceEpoch(at);
    return !now.isBefore(last.add(_waitFor(entry)));
  }

  /// How long [entry]'s outcome keeps the episode out of the sweep.
  Duration _waitFor(Map entry) {
    if (entry['outcome'] == SubtitleBackfillOutcome.noneOffered.name) {
      return noneOfferedWait;
    }
    final tries = (entry['tries'] as int?) ?? 1;
    final shift = (tries - 1).clamp(0, 10);
    final wait = failureWait * (1 << shift);
    return wait > noneOfferedWait ? noneOfferedWait : wait;
  }

  /// Records the [outcome] of an attempt on [rec] made at [now]. A success
  /// (or an episode that already had subtitles) clears its entry.
  Future<void> note(
    DownloadRecord rec,
    SubtitleBackfillOutcome outcome,
    DateTime now,
  ) async {
    switch (outcome) {
      case SubtitleBackfillOutcome.saved:
      case SubtitleBackfillOutcome.alreadyHas:
        _memory.remove(rec.id);
        await _box?.delete(rec.id);
      case SubtitleBackfillOutcome.noneOffered:
      case SubtitleBackfillOutcome.failed:
        final previous = _entry(rec);
        final tries =
            outcome == SubtitleBackfillOutcome.failed &&
                previous?['outcome'] == SubtitleBackfillOutcome.failed.name
            ? ((previous?['tries'] as int?) ?? 1) + 1
            : 1;
        final entry = {
          'key': rec.storageKey,
          'outcome': outcome.name,
          'at': now.millisecondsSinceEpoch,
          'tries': tries,
        };
        _memory[rec.id] = entry;
        await _box?.put(rec.id, entry);
      case SubtitleBackfillOutcome.skipped:
        break;
    }
  }
}

/// A gentle background pass that fetches the missing subtitles of finished
/// downloads, one episode at a time.
///
/// It picks every finished download that can be re-resolved
/// ([subtitleBackfillEligible]), has no usable subtitle file
/// ([usableSubtitlesFor]) and is not waiting in the [ledger], and asks
/// [backfill] for each in turn, with [gap] between episodes and at most
/// [maxPerRun] per run. It stops when the network goes ([offline]) and waits
/// while downloads are running ([busy]), so it never competes with them.
/// Only one run happens at a time; asking again while one runs is ignored.
///
/// [noteFinished] covers a download that finished without subtitles: it is
/// checked on its own after [finishedDelay], which leaves the download's own
/// subtitle fetch time to land first.
class SubtitleBackfillSweep {
  /// Creates a sweep over [records].
  SubtitleBackfillSweep({
    required Iterable<DownloadRecord> Function() records,
    required Future<SubtitleBackfillResult> Function(DownloadRecord) backfill,
    required SubtitleBackfillLedger ledger,
    required bool Function() offline,
    bool Function()? busy,
    this.gap = const Duration(seconds: 4),
    this.finishedDelay = const Duration(seconds: 30),
    this.busyRetry = const Duration(minutes: 5),
    this.maxPerRun = 40,
    DateTime Function()? now,
  }) : _records = records,
       _backfill = backfill,
       _ledger = ledger,
       _offline = offline,
       _busy = busy ?? _never,
       _now = now ?? DateTime.now;

  static bool _never() => false;

  final Iterable<DownloadRecord> Function() _records;
  final Future<SubtitleBackfillResult> Function(DownloadRecord) _backfill;
  final SubtitleBackfillLedger _ledger;
  final bool Function() _offline;
  final bool Function() _busy;
  final DateTime Function() _now;

  /// Pause between two episodes of one run.
  final Duration gap;

  /// Wait after a download finishes before its subtitles are checked.
  final Duration finishedDelay;

  /// Wait before a run that found downloads running tries again.
  final Duration busyRetry;

  /// Most episodes one run asks for; the rest wait for the next run.
  final int maxPerRun;

  Future<int>? _running;
  Timer? _retry;
  final Map<String, Timer> _finished = {};
  bool _disposed = false;

  /// True when [rec] is one the sweep would try now.
  bool needsBackfill(DownloadRecord rec) {
    if (!subtitleBackfillEligible(rec)) return false;
    if (!_ledger.due(rec, _now())) return false;
    try {
      if (!File(rec.filePath!).existsSync()) return false;
    } on FileSystemException {
      return false;
    }
    return usableSubtitlesFor(rec).isEmpty;
  }

  /// Runs one pass, or joins the pass already running. Completes with how
  /// many episodes got subtitles.
  Future<int> run() => _running ??= _run().whenComplete(() => _running = null);

  Future<int> _run() async {
    if (_disposed || _offline()) return 0;
    if (_busy()) {
      _scheduleRetry();
      return 0;
    }
    final todo = [
      for (final rec in _records())
        if (needsBackfill(rec)) rec,
    ];
    if (todo.isEmpty) return 0;
    AppLogger.instance.log(
      '[subtitle-backfill] ${todo.length} downloaded episode(s) without '
      'subtitles',
    );
    var added = 0;
    var asked = 0;
    for (final rec in todo) {
      if (_disposed || _offline()) break;
      if (_busy()) {
        _scheduleRetry();
        break;
      }
      if (asked >= maxPerRun) {
        _scheduleRetry();
        break;
      }
      if (asked > 0 && gap > Duration.zero) {
        await Future<void>.delayed(gap);
        if (_disposed) break;
      }
      asked++;
      if (await _one(rec)) added++;
    }
    if (added > 0) {
      AppLogger.instance.log(
        '[subtitle-backfill] subtitles added for $added episode(s)',
      );
    }
    return added;
  }

  /// Backfills [rec] and remembers the outcome. True when subtitles were
  /// saved.
  Future<bool> _one(DownloadRecord rec) async {
    SubtitleBackfillResult result;
    try {
      result = await _backfill(rec);
    } catch (e) {
      result = SubtitleBackfillResult(
        SubtitleBackfillOutcome.failed,
        reason: '$e',
      );
    }
    if (_disposed) return false;
    await _ledger.note(rec, result.outcome, _now());
    if (result.outcome != SubtitleBackfillOutcome.saved &&
        result.outcome != SubtitleBackfillOutcome.alreadyHas) {
      AppLogger.instance.log(
        '[subtitle-backfill] ${rec.showTitle} · ${rec.episodeTitle}: '
        '${result.outcome.name}'
        '${result.reason == null ? '' : ' (${result.reason})'}',
      );
    }
    return result.outcome == SubtitleBackfillOutcome.saved;
  }

  /// A run was cut short (downloads running, per-run cap): try again later.
  void _scheduleRetry() {
    if (_disposed || (_retry?.isActive ?? false)) return;
    _retry = Timer(busyRetry, () => unawaited(run()));
  }

  /// Call when the download [rec] has just finished: after [finishedDelay]
  /// it is backfilled on its own when it still has no usable subtitles.
  void noteFinished(DownloadRecord rec) {
    if (_disposed || _finished.containsKey(rec.id)) return;
    _finished[rec.id] = Timer(finishedDelay, () {
      _finished.remove(rec.id);
      if (_disposed || _offline()) return;
      final current = _records().where((r) => r.id == rec.id).firstOrNull;
      if (current == null || !needsBackfill(current)) return;
      unawaited(_one(current));
    });
  }

  /// Stops the timers; a pass in flight ends after its current episode.
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    for (final timer in _finished.values) {
      timer.cancel();
    }
    _finished.clear();
  }
}
