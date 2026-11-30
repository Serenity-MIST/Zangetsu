import 'desktop_download_thumbnails.dart';
import 'download_folder_sync.dart';
import 'downloaded_show_details.dart';
import 'folder_manifest_scanner.dart';
import '../platform/app_paths.dart';
import 'desktop_download_retry.dart';
import 'desktop_download_recovery.dart';
import '../desktop/desktop_storage.dart';
import 'download_failure.dart';
import 'package:crypto/crypto.dart';
import 'dart:math';
import 'package:path/path.dart' as p;
import 'file_audio_transaction.dart';
import 'desktop_file_audio.dart';
import 'desktop_audio_mux.dart';
import 'desktop_dash_downloader.dart';
import 'download_link_label.dart' show downloadServerName;
import 'download_server_preference.dart';
import 'transfer_slots.dart';
import 'direct_file_connections.dart';
import 'desktop_direct_resume.dart';
import 'subtitle_selection.dart';
import 'subtitle_backfill.dart';
import 'subtitle_sidecars.dart';
import '../playback/playback_prefs.dart';
import '../playback/skip_service.dart';
import 'dart:async';
import 'package:watch_app/core/hive/safe_box.dart';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../boot_network.dart';
import '../logging/app_logger.dart';
import '../models/episode.dart';
import '../models/video_source.dart';
import '../platform/apple_tv.dart';
import '../repository/catalogue_repository.dart';
import '../torrent/torrent_download_service.dart';
import '../torrent/torrent_prefs.dart';
import '../zmode/metadata_repository.dart';
import '../zmode/zmode_ids.dart';
import 'download_prefs.dart';
import 'hls_downloader.dart';
import 'hls_download_journal.dart';
import 'download_record.dart';
import 'download_service.dart';
import 'external_subtitle_export.dart';
import 'video_destination.dart';
// Windows desktop additions: queue panel numbers, recycle-bin deletes, close
// guard / tray registration and taskbar + notification signals.
import '../desktop/desktop_background_work.dart';
import 'desktop_download_signals.dart';
import 'download_live_stats.dart';
import 'download_recycle.dart';

/// Owns offline downloads. Direct-file (MP4/MKV) sources go through
/// background_downloader (true background); HLS (m3u8) sources go through the
/// in-app [HlsDownloader] (segment fetch + decrypt + concat, foreground). Both
/// finish in the public Downloads folder. Records persist in the Hive
/// `downloads` box so the library survives restarts. A [ChangeNotifier] so the
/// UI can rebuild live. See docs/downloads-feature.md.
class DownloadManager extends ChangeNotifier {
  /// Optional transports support isolated offline integration checks; normal
  /// callers use the shared native downloader and standard HTTP timeouts.
  DownloadManager(
    this._repo, [
    DownloadPrefs? downloadPrefs,
    TorrentDownloadService? torrentSvc,
    Dio? downloadClient,
    FileDownloader? fileDownloader,
    DesktopFileAudio? fileAudio,
    Future<void> Function(DownloadRecord)? writeAudioCheckpoint,
    Future<void> Function(DownloadRecord)? writeCompletedRecord,
    DesktopDownloadRecovery? localRecovery,
    DesktopDownloadRetry? retryScheduler,
  ]) : _downloadPrefs = downloadPrefs ?? DownloadPrefs(),
       _torrentSvc = torrentSvc ?? TorrentDownloadService(),
       _dl = fileDownloader,
       _fileAudio = fileAudio ?? DesktopFileAudio(),
       _writeAudioCheckpoint = writeAudioCheckpoint,
       _writeCompletedRecord = writeCompletedRecord,
       _localRecovery = localRecovery ?? DesktopDownloadRecovery(),
       _retryScheduler = retryScheduler ?? DesktopDownloadRetry(),
       _dio =
           downloadClient ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 20),
               receiveTimeout: const Duration(seconds: 30),
             ),
           );

  /// The ROUTER, not the source repository.
  ///
  /// It dispatches on the url, so a `zm://` episode reaches the metadata
  /// catalogue, which resolves the matched source itself. Asking
  /// [SourceRepository] directly threw `Provider not loaded: zm` for every
  /// metadata title — caught below and shown as "Resolve failed", so no Z Mode
  /// title could be downloaded at all. Same mistake [SubscriptionChecker] had.
  final CatalogueRepository _repo;
  final DownloadPrefs _downloadPrefs;
  final DesktopDownloadRecovery _localRecovery;
  final DesktopDownloadRetry _retryScheduler;
  Future<void> _automaticRetryWork = Future.value();
  final Map<String, String> _restoredPendingRetries = {};
  Future<void>? _localRecoveryWork;
  final DesktopFileAudio _fileAudio;
  final Future<void> Function(DownloadRecord)? _writeAudioCheckpoint;
  final Future<void> Function(DownloadRecord)? _writeCompletedRecord;
  final Set<String> _finalizingFiles = {};
  final Set<Future<void>> _subtitleWork = {};
  final Set<Future<void>> _foregroundHlsWork = {};
  final Map<String, ({String storageKey, Future<void> done})>
  _foregroundHlsAttempts = {};
  final Map<String, String> _deferredHlsReplacements = {};
  final Map<String, Completer<void>> _finalizationDone = {};
  // A new attempt must not reuse an ID while deletion still owns its files.
  final Map<String, Completer<void>> _deletionDone = {};
  final Set<String> _pendingAudioResumes = {};
  final TorrentDownloadService _torrentSvc;

  /// Latest torrent-download progress per id (peers/speed for the UI), kept
  /// out of [DownloadRecord] so it isn't persisted every tick.
  final Map<String, TorrentDownloadProgress> torrentProgress = {};

  static const String boxName = 'downloads';
  static const String _sharedDir = 'Zangetsu';

  /// Keep only the requested cut's links.
  ///
  /// Phone and TV (upstream): filter only when the list clearly supplies both
  /// cuts; single-cut and unlabelled lists stay untouched.
  /// Windows: never replace an explicitly requested cut with a known different
  /// cut, so any known cut filters. Fully unlabelled lists may contain
  /// multi-audio files and stay intact on every platform.
  static List<VideoSource> sourcesForDownloadCategory(
    List<VideoSource> sources,
    String category,
  ) {
    final wanted = switch (category) {
      'sub' => AudioKind.sub,
      'dub' => AudioKind.dub,
      _ => AudioKind.unknown,
    };
    if (wanted == AudioKind.unknown) return sources;

    if (defaultTargetPlatform != TargetPlatform.windows) {
      final hasSub = sources.any((source) => source.kind == AudioKind.sub);
      final hasDub = sources.any((source) => source.kind == AudioKind.dub);
      if (!hasSub || !hasDub) return sources;
    } else {
      final hasKnownCut = sources.any(
        (source) => source.kind != AudioKind.unknown,
      );
      if (!hasKnownCut) return sources;
    }

    return sources.where((source) => source.kind == wanted).toList();
  }

  static Future<void> init() async {
    if (!Hive.isBoxOpen(boxName)) {
      await openBoxSafely<Map>(boxName);
    }
  }

  Box<Map> get _box => Hive.box<Map>(boxName);
  FileDownloader? _dl;
  FileDownloader get _fileDownloader => _dl ??= FileDownloader();
  // Throttles direct-file (MP4) downloads to the "Parallel downloads" setting.
  // background_downloader runs enqueued tasks concurrently, so without this the
  // limit was silently HLS-only. The queue holds extras until a slot frees.
  final MemoryTaskQueue _mp4Queue = MemoryTaskQueue();
  TransferSlots? _desktopTransferSlots;
  TransferSlots get _desktopSlots =>
      _desktopTransferSlots ??= TransferSlots(_downloadPrefs.parallelDownloads);

  // Small HTTP client for fetching subtitle sidecar files (they're tiny, so a
  // direct GET in the UI isolate beats threading them through the downloaders).
  final Dio _dio;

  /// In-memory cache of records, keyed by id (mirrors the Hive box).
  final Map<String, DownloadRecord> _records = {};
  final Set<String> _publishingExternalSubtitles = {};
  // Live DownloadTask objects for in-session control (pause/resume/move).
  final Map<String, DownloadTask> _tasks = {};
  final Set<String> _singleConnectionIds = {};
  // Remaining fallback mirrors per record (CloudStream-style try-next): when a
  // download fails or saves a web page, we advance to the next candidate.
  final Map<String, List<VideoSource>> _candidates = {};
  StreamSubscription<TaskUpdate>? _sub;
  Future<void>? _desktopRecovery;
  Future<void> _retiredCleanup = Future.value();
  Object? _desktopRecoveryError;
  bool _disposed = false;

  // ── Live progress (Windows, dl-5 / dl-7) ──────────────────────────────────
  // Per-record progress notifiers so one tile can repaint without the whole
  // library regrouping on every tick.
  final Map<String, ValueNotifier<double>> _progressNotifiers = {};
  // Speed / time left per downloading record; memory only.
  final Map<String, DownloadLiveStats> _liveStats = {};
  // Rate estimators for transports that only report a fraction (HLS).
  final Map<String, ProgressRateEstimator> _rateEstimators = {};
  // When each record's progress was last written to Hive.
  final Map<String, int> _lastProgressSave = {};
  // Records whose newest progress is only in memory (flushed on dispose).
  final Set<String> _unsavedProgress = {};
  // Last time a progress tick was allowed to notify every listener.
  int _lastProgressNotify = 0;
  // Records the user asked to download next while they were not yet waiting
  // in the slot queue (paused, failed or still resolving), dl-6.
  final Set<String> _promoteWhenQueued = {};
  // Whether this instance registered itself with the close guard / tray.
  bool _registeredBackgroundWork = false;

  /// Progress is saved at most this often while only the percentage moves.
  static const int progressSaveIntervalMs = 5000;

  /// Fallback whole-manager notify rate for progress-only changes, so screens
  /// that still read records from [all] keep moving about once a second.
  static const int progressNotifyIntervalMs = 1000;

  /// Clock for the progress throttles; tests replace it.
  @visibleForTesting
  int Function() progressClock = () => DateTime.now().millisecondsSinceEpoch;

  /// Wire notifications + the update streams. Call once at app start.
  void setup() {
    for (final raw in _box.values) {
      final r = DownloadRecord.fromMap(raw);
      _records[r.id] = r;
      if (r.autoResumePending && r.status != DownloadStatus.paused) {
        _restoredPendingRetries[r.id] = r.storageKey;
      }
    }
    // Windows desktop: let the close guard / tray see running downloads, and
    // drive taskbar progress + finish notifications from this manager.
    if (defaultTargetPlatform == TargetPlatform.windows) {
      DesktopBackgroundWork.register(
        'downloads',
        // Internal name only (never shown), so it stays English.
        label: 'downloads',
        activeCount: () => activeCount,
        pauseAll: pauseAll,
      );
      _registeredBackgroundWork = true;
      DesktopDownloadSignals.instance.attachVideos(this);
    }
    // background_downloader persists to Application Support, which tvOS cannot
    // create — constructing FileDownloader there logs errors and can stall boot.
    if (isAppleTv) {
      _listenTorrentDownloads();
      return;
    }
    final dl = _fileDownloader;
    dl.configureNotification(
      running: const TaskNotification('Downloading', '{filename}'),
      complete: const TaskNotification('Downloaded', '{filename}'),
      error: const TaskNotification('Download failed', '{filename}'),
      progressBar: true,
    );
    _sub = dl.updates.listen(_onUpdate);
    if (Platform.isWindows) {
      _raiseDesktopEngineLimit(dl);
      // Rows waiting for the network try again the moment it is back.
      BootConnectivity.instance.addReconnectTask(wakeNetworkWaiters);
      _desktopRecovery = _recoverDesktopTransfers();
      _retiredCleanup = _desktopRecovery!.then((_) async {
        if (_desktopRecoveryError == null) {
          // First, so the queue panel does not list last session's dead
          // entries for long (the library never shows them).
          await _removeDeadRecords();
          await _cleanupRetiredCompletedFiles();
          await recoverLocalFiles();
          // After the library is complete: fetch missing subtitles gently.
          unawaited(_startSubtitleSweep());
          // Only boot-restored intent is rearmed here. Jobs accepted while
          // startup cleanup runs already belong to their original batch loop.
          for (final entry in _restoredPendingRetries.entries.toList()) {
            final record = _records[entry.key];
            if (record != null && record.storageKey == entry.value) {
              _armPendingRetry(record);
            }
          }
          _restoredPendingRetries.clear();
        }
      });
      unawaited(_retiredCleanup);
    }
    // Route MP4 downloads through the concurrency-limited queue.
    _mp4Queue.maxConcurrent = _downloadPrefs.parallelDownloads;
    dl.addTaskQueue(_mp4Queue);
    // A task the queue couldn't enqueue at all (rare) → same fallback as a
    // failed start: try the next mirror, else mark failed.
    _mp4Queue.enqueueErrors.listen((task) async {
      if (Platform.isWindows) _desktopSlots.release(task.taskId);
      final rec = _records[task.taskId];
      if (rec == null || rec.status == DownloadStatus.canceled) return;
      AppLogger.instance.log(
        "[download] MP4 couldn't enqueue — ${rec.showTitle} · "
        '${rec.episodeTitle} [${rec.quality}]',
        level: 'E',
      );
      if (await _tryNext(rec)) return;
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () => "Couldn't start download",
        ),
      );
      notifyListeners();
    });
    _listenBackgroundService();
    _listenTorrentDownloads();
    unawaited(_recoverBackgroundHlsJobs());
  }

  /// How many tasks the Windows download engine may run at once: every
  /// episode "Parallel downloads" allows, plus every connection
  /// "Connections per download" gives each of them (a split file runs as one
  /// parent task and one task per connection).
  static const int desktopEngineTaskLimit =
      DownloadPrefs.parallelMax * (DownloadPrefs.connectionsMax + 1);

  /// background_downloader's desktop engine runs at most 10 tasks by
  /// default, and a split file's connection tasks queue in that same line
  /// behind their parent, which keeps its place while it waits for them. So
  /// with 3 episodes at 8 connections only 7 connections ran in all, and 10
  /// split episodes at once never moved. Our own slots already cap how many
  /// episodes run, so the engine only needs room for all of them plus their
  /// connections.
  void _raiseDesktopEngineLimit(FileDownloader dl) {
    try {
      unawaited(
        dl
            .configure(
              desktopConfig: (
                Config.holdingQueue,
                (desktopEngineTaskLimit, null, null),
              ),
            )
            .then((results) {
              for (final (item, error) in results) {
                if (error.isEmpty) continue;
                AppLogger.instance.log(
                  '[download] engine config $item not applied — $error',
                  level: 'W',
                );
              }
            })
            .catchError((Object e) {
              AppLogger.instance.log(
                '[download] engine limit not raised — $e',
                level: 'W',
              );
            }),
      );
    } catch (e) {
      // Test doubles of FileDownloader without configure().
      AppLogger.instance.log(
        '[download] engine limit not raised — $e',
        level: 'W',
      );
    }
  }

  /// Desktop workers live in this process. Reconcile their real inventory
  /// before admitting new work; saved labels alone are not running transfers.
  Future<void> _recoverDesktopTransfers() async {
    try {
      final tasks = await _fileDownloader.allTasks(allGroups: true);
      if (_disposed) return;
      final byId = {for (final task in tasks) task.taskId: task};
      for (final rec in _records.values.toList()) {
        if (_disposed) return;
        if (rec.isTorrent) continue;
        final task = byId[rec.id];
        if (task is DownloadTask) _tasks[rec.id] = task;
        final interrupted = const {
          DownloadStatus.queued,
          DownloadStatus.resolving,
          DownloadStatus.downloading,
          DownloadStatus.finalizing,
        }.contains(rec.status);
        if (!interrupted) continue;
        if (rec.status == DownloadStatus.finalizing && rec.filePath != null) {
          final recovery = await FileAudioTransaction.recover(rec.filePath!);
          if (_disposed) return;
          if (recovery != null) {
            await _storeRestoredState(
              rec.copyWith(
                status: DownloadStatus.failed,
                error: () => recovery,
              ),
            );
            continue;
          }
        }
        if (rec.autoResumePending &&
            rec.retryAt != null &&
            rec.status == DownloadStatus.queued) {
          _tasks.remove(rec.id);
          if (task != null) await _fileDownloader.cancelTaskWithId(rec.id);
          continue;
        }
        if (task != null) {
          _desktopSlots.adopt(rec.id);
        } else if (rec.autoResumePending) {
          await _storeRestoredState(
            rec.copyWith(status: DownloadStatus.queued),
          );
        } else if (await _hasSavedHlsProgress(rec) ||
            await _hasDirectPartial(rec)) {
          if (_disposed) return;
          // An HLS or direct-file download the app closed on, with its
          // progress saved: it carries on by itself from the saved segment
          // (HLS) or the saved bytes (a Range request) after start-up.
          await _storeRestoredState(
            rec.copyWith(
              status: DownloadStatus.queued,
              autoResumePending: true,
              retryAt: () => null,
              retryHost: () => null,
            ),
          );
          final restored = _records[rec.id];
          if (restored != null &&
              restored.storageKey == rec.storageKey &&
              restored.status == DownloadStatus.queued) {
            _restoredPendingRetries[rec.id] = rec.storageKey;
          }
        } else {
          // Preserve partial bytes and metadata. Resume resolves a fresh URL
          // rather than leaving a dead process's job permanently downloading.
          await _storeRestoredState(
            rec.copyWith(status: DownloadStatus.paused),
          );
        }
      }
      if (!_disposed) notifyListeners();
    } catch (error) {
      // Fail closed: an unknown native inventory cannot safely admit more work.
      _desktopRecoveryError = error;
    }
  }

  /// Windows: true when [rec] has a resumable HLS partial (and its progress
  /// file) on disk.
  Future<bool> _hasSavedHlsProgress(DownloadRecord rec) async {
    if (!Platform.isWindows || rec.isTorrent || rec.filePath != null) {
      return false;
    }
    final output = _windowsHlsOutputOrNull(rec);
    return output != null && await HlsDownloader.hasResumableProgress(output);
  }

  /// Startup completion includes durable state/compaction, not just labels.
  /// Newer user pause/cancel/recreate intent wins during recovery awaits.
  Future<void> _storeRestoredState(DownloadRecord record) async {
    if (!_ownsDownloadGeneration(record) ||
        _records[record.id]?.status == DownloadStatus.paused) {
      return;
    }
    _records[record.id] = record;
    await _box.put(record.id, record.toMap());
  }

  /// Snapshot barrier for background restart cleanup without blocking Home.
  @visibleForTesting
  Future<void> get retiredCleanupCompleted => _retiredCleanup;

  /// Subtitle files share the video's name but are not video data.
  static const Set<String> _sidecarExtensions = {
    '.vtt',
    '.srt',
    '.ass',
    '.ssa',
    '.sub',
  };

  /// Windows start-up: removes downloads that failed (or turned out
  /// unsupported) in an earlier session and left nothing behind. The queue
  /// panel showed the reason when it happened; afterwards such an entry could
  /// never turn into a file, yet it stayed for ever. Entries with any file or
  /// partial data stay until the user retries or deletes them.
  Future<void> _removeDeadRecords() async {
    var removed = 0;
    // One directory listing per show folder, however many entries it has.
    final listings = <String, List<FileSystemEntity>>{};
    // Oldest first, so the entry kept for a show (below) is its newest.
    final records = _records.values.toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final rec in records) {
      if (_disposed) return;
      try {
        if (!await _isDeadRecord(rec, listings)) continue;
        // A retry or a new download started during the disk checks wins.
        if (_disposed || !identical(_records[rec.id], rec)) continue;
        if (_isLastLinkToShow(rec)) {
          _keptForShowLink[rec.id] = rec.storageKey;
          continue;
        }
        await delete(rec);
        removed++;
      } catch (_) {
        // Unsure, or it could not be removed: keep it, the next start retries.
      }
    }
    if (removed > 0) {
      AppLogger.instance.log(
        '[download] removed $removed failed download(s) with nothing saved',
      );
    }
  }

  /// Dead entries kept only because they hold a show's page link, ids and
  /// cover (record id to storage key). Never listed or retried; a new
  /// download of that episode gets a new storage key and is listed as usual.
  final Map<String, String> _keptForShowLink = {};

  bool _isHiddenLink(DownloadRecord r) =>
      (r.status == DownloadStatus.failed ||
          r.status == DownloadStatus.unsupported) &&
      _keptForShowLink.containsKey(r.id) &&
      _keptForShowLink[r.id] == r.storageKey;

  /// Files found on disk know no provider: the library opens their show page
  /// through a provider entry with the same title. True when [rec] is the
  /// last such entry of its show.
  bool _isLastLinkToShow(DownloadRecord rec) {
    final title = downloadTitleKey(rec.showTitle);
    if (title.isEmpty) return false;
    var foundOnDisk = false;
    for (final other in _records.values) {
      if (other.id == rec.id) continue;
      final sameShow =
          other.sourceId == rec.sourceId && other.showId == rec.showId;
      if (!other.recoveredFromDisk) {
        if (sameShow) return false;
      } else if (sameShow || downloadTitleKey(other.showTitle) == title) {
        foundOnDisk = true;
      }
    }
    return foundOnDisk;
  }

  /// True only for a failed / unsupported entry with no file, no partial
  /// bytes, nothing to resume and no work in progress. Anything that cannot
  /// be checked (a drive that is not plugged in) counts as alive.
  Future<bool> _isDeadRecord(
    DownloadRecord rec,
    Map<String, List<FileSystemEntity>> listings,
  ) async {
    if (rec.status != DownloadStatus.failed &&
        rec.status != DownloadStatus.unsupported) {
      return false;
    }
    if (rec.recoveredFromDisk || rec.pendingAudioFinalization) return false;
    // A finished download whose file is away (drive unplugged, folder moved)
    // is not a failed download: it comes back when the file does.
    if (rec.isSavedFileAway) return false;
    // An interrupted audio swap left a journal beside the file.
    if (rec.error == FileAudioTransaction.recoveryError) return false;
    if (_tasks.containsKey(rec.id) ||
        _finalizationDone.containsKey(rec.id) ||
        _foregroundHlsAttempts.containsKey(rec.id) ||
        _sweeping.contains(rec.id) ||
        torrentProgress.containsKey(rec.id)) {
      return false;
    }
    if (rec.isTorrent && rec.progress > 0) return false;
    // Media this entry owns, including older copies a retry kept.
    for (final path in {
      rec.filePath,
      rec.supersededPath,
      ...rec.retainedMediaPaths,
    }.whereType<String>()) {
      if (path.isEmpty) continue;
      if (isUriPath(path)) return false;
      if (await File(path).exists()) return false;
      if (!await _storageAccessible(path)) return false;
      // An interrupted audio swap holds the video in a hidden folder beside
      // its place, also after a Retry cleared the message that said so.
      final siblings = await _cachedListing(p.dirname(path), listings);
      for (final entity in siblings) {
        if (entity is Directory &&
            p.basename(entity.path).startsWith('.zangetsu-file-audio-') &&
            await File(
              p.join(entity.path, FileAudioTransaction.journalName),
            ).exists()) {
          return false;
        }
      }
    }
    // Partial HLS / DASH files sit in the show folder under the entry's name.
    String? folder;
    try {
      folder = _windowsVideoDirectory(rec);
    } catch (_) {
      // No download folder was ever chosen: nothing can be in it.
    }
    if (folder != null) {
      if (!await _storageAccessible(p.join(folder, 'x'))) return false;
      final listing = await _cachedListing(folder, listings);
      final stem = _mediaFileStem(rec);
      for (final entity in listing) {
        final name = p.basename(entity.path);
        if (!name.startsWith(stem) ||
            _sidecarExtensions.contains(p.extension(name).toLowerCase())) {
          continue;
        }
        if (entity is! File || await entity.length() > 0) return false;
      }
    }
    // Partial direct-file bytes are kept by the native downloader in its own
    // temp folder; its resume data tells whether there are any. (The HLS job
    // journal is not asked: Windows never writes one.) An unsupported
    // episode has no Retry, so leftover bytes of an older try are no use.
    if (rec.status == DownloadStatus.unsupported) return true;
    bool partial;
    try {
      partial = await _fileDownloader
          .taskCanResume(
            DownloadTask(taskId: rec.id, url: 'https://localhost/'),
          )
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      partial = rec.progress > 0;
    }
    return !partial;
  }

  /// The entries of [folder], read once per clean-up; none when it is gone.
  static Future<List<FileSystemEntity>> _cachedListing(
    String folder,
    Map<String, List<FileSystemEntity>> listings,
  ) async {
    final cached = listings[folder];
    if (cached != null) return cached;
    final dir = Directory(folder);
    return listings[folder] = await dir.exists()
        ? await dir.list(followLinks: false).toList()
        : const [];
  }

  /// Retire only files backed by an intact saved replacement. Keep metadata
  /// for unavailable volumes so an unplugged drive is never mistaken for a
  /// successful deletion. One record is processed at a time.
  Future<void> _cleanupRetiredCompletedFiles() async {
    for (final saved in _records.values.toList()) {
      if (_disposed) return;
      if (saved.status != DownloadStatus.done ||
          saved.retainedMediaPaths.isEmpty ||
          saved.filePath == null ||
          isUriPath(saved.filePath!)) {
        continue;
      }
      if (_finalizationDone.containsKey(saved.id)) continue;
      final finished = Completer<void>();
      _finalizationDone[saved.id] = finished;
      try {
        if (!await _replacementIntact(saved)) continue;
        for (final previous in saved.retainedMediaPaths) {
          if (_disposed || !await _replacementIntact(saved)) break;
          if (!isUriPath(previous) &&
              !_sameMediaPath(previous, saved.filePath!)) {
            await _deleteUnreferencedMedia(previous, saved.id);
          }
        }
        if (_disposed || !await _replacementIntact(saved)) continue;
        final remaining = <String>[];
        for (final previous in saved.retainedMediaPaths) {
          if (_sameMediaPath(previous, saved.filePath!)) continue;
          if (isUriPath(previous) ||
              await File(previous).exists() ||
              !await _storageAccessible(previous)) {
            remaining.add(previous);
          }
        }
        if (remaining.length != saved.retainedMediaPaths.length) {
          await _commitCompletedRecord(
            saved.copyWith(retainedMediaPaths: remaining),
          );
        }
      } catch (_) {
        // The current download remains valid; retained pointers allow another
        // attempt after storage/permissions recover on a subsequent launch.
      } finally {
        _finalizationDone.remove(saved.id);
        finished.complete();
      }
    }
    if (!_disposed) notifyListeners();
  }

  /// Validate current ownership and saved size before removing any older copy.
  Future<bool> _replacementIntact(DownloadRecord saved) async {
    final current = _records[saved.id];
    if (_disposed ||
        current?.status != DownloadStatus.done ||
        current?.filePath != saved.filePath) {
      return false;
    }
    try {
      final file = File(saved.filePath!);
      if (!await file.exists()) return false;
      final size = await file.length();
      return size > 0 && (saved.bytesTotal <= 0 || size == saved.bytesTotal);
    } catch (_) {
      return false;
    }
  }

  /// A missing file is definitive only when an ancestor on its volume exists.
  static Future<bool> _storageAccessible(String path) async {
    var directory = File(path).absolute.parent;
    try {
      while (true) {
        if (await directory.exists()) return true;
        final parent = directory.parent;
        if (parent.path == directory.path) return false;
        directory = parent;
      }
    } catch (_) {
      return false;
    }
  }

  /// Windows spelling/case differences do not create a second media file.
  static bool _sameMediaPath(String first, String second) {
    if (!Platform.isWindows || isUriPath(first) || isUriPath(second)) {
      return first == second;
    }
    return p.windows.normalize(p.windows.absolute(first)).toLowerCase() ==
        p.windows.normalize(p.windows.absolute(second)).toLowerCase();
  }

  /// New jobs and resume share the startup inventory barrier.
  Future<void> _awaitDesktopRecovery() async {
    await _desktopRecovery;
    if (_desktopRecoveryError != null) {
      throw StateError(
        'Could not inspect existing downloads. Restart the app before starting more.',
      );
    }
  }

  /// Apply a new "Parallel downloads" limit live to BOTH paths — the MP4 queue
  /// here and the HLS service — so a change takes effect on the current batch.
  /// Raising it starts queued episodes right away; lowering it only stops new
  /// ones spawning (running downloads are never interrupted).
  void setParallel(int n) {
    final v = n.clamp(DownloadPrefs.parallelMin, DownloadPrefs.parallelMax);
    _mp4Queue.maxConcurrent = v;
    if (Platform.isWindows) _desktopSlots.limit = v;
    // The queue only re-checks on add/finish, not when maxConcurrent changes —
    // so nudge it, otherwise raising the limit wouldn't start queued downloads
    // until the current one ended.
    _mp4Queue.advanceQueue();
    if (forwardsParallelToBackgroundService) {
      try {
        DownloadService.instance.invoke('setParallel', {'n': v});
      } catch (_) {}
    }
  }

  /// Whether [setParallel] mirrors the limit into the Android foreground
  /// download service. Windows (desktop slots above) and tvOS have no such
  /// service, so the call is skipped there instead of poking a missing plugin.
  @visibleForTesting
  static bool get forwardsParallelToBackgroundService =>
      !isAppleTv && !Platform.isWindows;

  /// Apply progress/done/failed events the foreground-service isolate sends for
  /// HLS downloads (live, while the UI is alive).
  void _listenBackgroundService() {
    // tvOS (and any host without the plugin) — touching FlutterBackgroundService
    // throws as soon as the platform instance is read.
    if (isAppleTv) return;
    try {
      final svc = DownloadService.instance;
      svc.on('progress').listen((d) {
        final id = d?['id'] as String?;
        if (id == null) return;
        final rec = _records[id];
        if (rec == null || rec.status == DownloadStatus.canceled) return;
        final p = (d?['progress'] as num?)?.toDouble() ?? rec.progress;
        // Same as before on phone (save + notify); throttled on Windows.
        _putProgress(
          rec.copyWith(status: DownloadStatus.downloading, progress: p),
        );
      });
      svc.on('done').listen((d) async {
        final id = d?['id'] as String?;
        if (id == null) return;
        final rec = _records[id];
        if (rec == null || rec.status == DownloadStatus.canceled) return;
        _candidates.remove(id);
        var path = d?['filePath'] as String?;
        // The isolate handed back the local .ts temp; remux it to a real .mp4
        // (Android) and move it into shared storage / the user's SAF folder here.
        if (path != null && d?['needsFinalize'] == true) {
          // Say so. Joining, remuxing and moving rewrite the whole file, and
          // the progress bar only ever measured the fetch — so it has been
          // sitting at 100% through all of it, looking hung.
          _put(rec.copyWith(status: DownloadStatus.finalizing));
          notifyListeners();
          final finalized = await _finalizeHls(
            path,
            customUri: d?['customUri'] as String?,
            subDir: d?['sharedSubDir'] as String?,
          );
          if (finalized != null) path = finalized;
        }
        await _markDone(rec, path);
        notifyListeners();
      });
      svc.on('failed').listen((d) async {
        final id = d?['id'] as String?;
        if (id == null) return;
        final rec = _records[id];
        if (rec == null || d?['canceled'] == true) return;
        final err = d?['error'] as String? ?? 'Download failed';
        AppLogger.instance.log(
          '[download] HLS failed — ${rec.showTitle} · ${rec.episodeTitle} '
          '[${rec.quality}]: $err',
          level: 'E',
        );
        if (await _tryNext(rec)) return; // fell back to another mirror
        _put(rec.copyWith(status: DownloadStatus.failed, error: () => err));
        notifyListeners();
      });
    } catch (_) {
      // Plugin absent — HLS background path unavailable on this platform.
    }
  }

  /// Apply progress events from the native torrent download engine onto records
  /// (peers/speed are cached in [torrentProgress] for the UI).
  void _listenTorrentDownloads() {
    // Android-only Method/EventChannel — tvOS has no torrent engine.
    if (isAppleTv) return;
    _torrentSvc.events().listen((p) async {
      final rec = _records[p.id];
      if (rec == null || rec.status == DownloadStatus.canceled) return;
      torrentProgress[p.id] = p;
      switch (p.status) {
        case 'done':
          _candidates.remove(p.id);
          await _markDone(rec, p.filePath);
        case 'failed':
          _put(
            rec.copyWith(
              status: DownloadStatus.failed,
              error: () => p.error ?? 'Torrent download failed',
            ),
          );
        case 'paused':
          _put(rec.copyWith(status: DownloadStatus.paused));
        default: // queued | downloading | copying — keep it "downloading"
          // Progress tick: throttled save/notify on Windows (dl-7).
          _putProgress(
            rec.copyWith(
              status: DownloadStatus.downloading,
              progress: p.progress,
            ),
            bytesPerSecond: p.downSpeedBps > 0
                ? p.downSpeedBps.toDouble()
                : null,
          );
          return;
      }
      notifyListeners();
    });
  }

  /// Apply completion markers the background service wrote while the UI was
  /// away (app backgrounded or killed), finalizing + marking done. Safe to
  /// call on every resume: handled markers are deleted, and records already
  /// done/canceled are skipped. Non-blocking; call with unawaited.
  Future<void> reconcileBackgroundResults() => _reconcileServiceResults();

  /// Read completion markers written by the service while the app was killed,
  /// apply them to records, then delete them.
  Future<void> _reconcileServiceResults() async {
    try {
      final dir = await DownloadService.resultsDir();
      if (!await dir.exists()) return;
      for (final entity in dir.listSync()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        try {
          final m = jsonDecode(await entity.readAsString()) as Map;
          final id = m['id'] as String?;
          final rec = id == null ? null : _records[id];
          if (rec != null &&
              rec.status != DownloadStatus.done &&
              rec.status != DownloadStatus.canceled) {
            final status = m['status'] as String?;
            if (status == 'done') {
              _candidates.remove(id);
              var path = m['filePath'] as String?;
              // App was killed before the live finalize ran — remux + move now.
              if (path != null && m['needsFinalize'] == true) {
                _put(rec.copyWith(status: DownloadStatus.finalizing));
                notifyListeners();
                final finalized = await _finalizeHls(
                  path,
                  customUri: m['customUri'] as String?,
                  subDir: m['sharedSubDir'] as String?,
                );
                if (finalized != null) path = finalized;
              }
              await _markDone(rec, path);
            } else if (status == 'failed') {
              final err = m['error'] as String? ?? 'Download failed';
              AppLogger.instance.log(
                '[download] HLS failed (finished offline) — '
                '${rec.showTitle} · ${rec.episodeTitle}: $err',
                level: 'E',
              );
              _put(
                rec.copyWith(status: DownloadStatus.failed, error: () => err),
              );
            }
          }
        } catch (_) {}
        try {
          await entity.delete();
        } catch (_) {}
      }
      notifyListeners();
    } catch (_) {}
  }

  /// Reconcile completed work first, then ask the foreground service to resume
  /// any HLS jobs whose isolate was stopped with the app process.
  Future<void> _recoverBackgroundHlsJobs() async {
    await _reconcileServiceResults();
    try {
      final journal = await DownloadService.jobJournal();
      var hasPendingJobs = false;
      for (final job in await journal.pending()) {
        final id = job['id'] as String?;
        final rec = id == null ? null : _records[id];
        if (rec == null ||
            rec.isTorrent ||
            rec.status == DownloadStatus.done ||
            rec.status == DownloadStatus.failed ||
            rec.status == DownloadStatus.canceled ||
            rec.status == DownloadStatus.unsupported) {
          if (id != null) await journal.remove(id);
          continue;
        }
        hasPendingJobs = true;
      }
      if (!hasPendingJobs) return;

      final service = DownloadService.instance;
      if (await service.isRunning()) {
        service.invoke('sync');
      } else {
        await service.startService();
      }
    } catch (e) {
      AppLogger.instance.log(
        '[download] could not resume background HLS jobs: $e',
        level: 'W',
      );
    }
  }

  @override
  void dispose() {
    // Save any progress that so far only lived in memory (dl-7).
    _flushUnsavedProgress();
    if (_registeredBackgroundWork) {
      DesktopBackgroundWork.unregister('downloads');
      DesktopDownloadSignals.instance.detachVideos(this);
      _registeredBackgroundWork = false;
    }
    _disposed = true;
    BootConnectivity.instance.removeReconnectTask(wakeNetworkWaiters);
    // Background subtitle sweep: pending start, timers, listener, Hive box.
    _stopSubtitleSweep();
    _retryScheduler.dispose();
    _pendingAudioResumes.clear();
    _sub?.cancel();
    _desktopTransferSlots?.close();
    super.dispose();
  }

  // ── Reads ────────────────────────────────────────────────────────────────

  List<DownloadRecord> get all =>
      _records.values.toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

  /// Statuses that are moving data or waiting for a slot right now (paused
  /// and failed are not "running" for the close guard or the taskbar).
  static const Set<DownloadStatus> runningStatuses = {
    DownloadStatus.queued,
    DownloadStatus.resolving,
    DownloadStatus.downloading,
    DownloadStatus.finalizing,
  };

  /// How many downloads are running or waiting for a slot (close guard,
  /// tray and taskbar use this).
  int get activeCount =>
      _records.values.where((r) => runningStatuses.contains(r.status)).length;

  /// Everything the Windows queue panel lists (dl-5): running, waiting,
  /// paused, failed and unsupported items, in queue order (oldest first) with
  /// the item currently transferring before the ones still waiting. The
  /// library hides failed ones, so this is where they are told and cleared.
  List<DownloadRecord> get queueItems {
    int rank(DownloadRecord r) => switch (r.status) {
      DownloadStatus.downloading || DownloadStatus.finalizing => 0,
      DownloadStatus.resolving => 1,
      DownloadStatus.queued => 2,
      DownloadStatus.paused => 3,
      _ => 4,
    };
    final items =
        _records.values
            .where(
              (r) =>
                  runningStatuses.contains(r.status) ||
                  r.status == DownloadStatus.paused ||
                  ((r.status == DownloadStatus.failed ||
                          r.status == DownloadStatus.unsupported) &&
                      !_isHiddenLink(r)),
            )
            .toList()
          ..sort((a, b) {
            final byRank = rank(a).compareTo(rank(b));
            if (byRank != 0) return byRank;
            // Waiting items follow the real slot order when one is known.
            final slotA = _desktopTransferSlots?.waitingPosition(a.id) ?? -1;
            final slotB = _desktopTransferSlots?.waitingPosition(b.id) ?? -1;
            if (slotA != slotB && slotA >= 0 && slotB >= 0) {
              return slotA.compareTo(slotB);
            }
            if (slotA >= 0 && slotB < 0) return -1;
            if (slotB >= 0 && slotA < 0) return 1;
            return a.createdAt.compareTo(b.createdAt);
          });
    return items;
  }

  /// Live progress of one record (dl-7). A tile listens to this instead of
  /// the whole manager so only that tile repaints on each tick.
  ValueListenable<double> progressListenable(String id) =>
      _progressNotifiers.putIfAbsent(
        id,
        () => ValueNotifier<double>(_records[id]?.progress ?? 0),
      );

  /// Speed and time left of a downloading record, or null when unknown.
  DownloadLiveStats? liveStatsOf(String id) {
    final record = _records[id];
    if (record == null || record.status != DownloadStatus.downloading) {
      return null;
    }
    // Torrents report their own rate through the torrent engine.
    final torrent = torrentProgress[id];
    if (record.isTorrent && torrent != null && torrent.downSpeedBps > 0) {
      final remaining = record.bytesTotal > 0
          ? (1 - record.progress).clamp(0.0, 1.0) * record.bytesTotal
          : null;
      return DownloadLiveStats(
        bytesPerSecond: torrent.downSpeedBps.toDouble(),
        timeLeft: remaining == null
            ? null
            : Duration(seconds: (remaining / torrent.downSpeedBps).round()),
      );
    }
    return _liveStats[id];
  }

  /// Current transfer rate in bytes per second, or null when unknown.
  double? speedOf(String id) => liveStatsOf(id)?.bytesPerSecond;

  /// Estimated time until the record finishes, or null when unknown.
  Duration? timeLeftOf(String id) => liveStatsOf(id)?.timeLeft;

  /// Whether 'Download next' (dl-6) can promote [r]: it is waiting for a
  /// slot, or is paused / failed / resolving and would join the queue.
  bool canMoveToFront(DownloadRecord r) {
    if (!Platform.isWindows || r.isTorrent) return false;
    final current = _records[r.id] ?? r;
    if (_desktopTransferSlots?.isWaiting(r.id) == true) {
      // Already first in line: nothing to move.
      return _desktopTransferSlots!.waitingPosition(r.id) != 0;
    }
    return const {
      DownloadStatus.queued,
      DownloadStatus.resolving,
      DownloadStatus.paused,
      DownloadStatus.failed,
    }.contains(current.status);
  }

  /// Records grouped by show, newest show first.
  Map<String, List<DownloadRecord>> get byShow {
    final out = <String, List<DownloadRecord>>{};
    for (final r in all) {
      (out[r.showId] ??= []).add(r);
    }
    return out;
  }

  DownloadRecord? recordFor(
    String sourceId,
    String showId,
    String episodeId, {
    String? category,
  }) => _records[_idFor(sourceId, showId, episodeId, category: category)];

  /// Finished download for this episode, even when today's title page differs
  /// from the one it was saved from (source page then, metadata page now —
  /// the keys embed the opening page). Exact keys first; then the source
  /// episode URL (identical URL = identical file); then MAL id + episode
  /// number. Title-only matching is deliberately absent: remakes share
  /// titles, and playing the wrong file is worse than streaming.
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
  }) async {
    final exact = recordFor(sourceId, showId, episodeId, category: category);
    bool eligible(DownloadRecord r) =>
        !Platform.isWindows ||
        ((category == null || r.category == category) &&
            (season == null || r.season == season));
    if (exact != null && eligible(exact) && await filePresent(exact))
      return exact;
    final candidates = <DownloadRecord>[];
    for (final r in _records.values) {
      if (r.status != DownloadStatus.done || !eligible(r)) continue;
      if (episodeUrl != null &&
          episodeUrl.isNotEmpty &&
          r.episodeUrl == episodeUrl) {
        candidates.insert(0, r);
        continue;
      }
      // Same catalogue title (any id we saved) plus the same episode number.
      // TMDB ids live in separate movie and series namespaces, and a series id
      // is shared by every season, so those also need a matching kind/season.
      final sameTitle =
          (malId != null && r.malId == malId) ||
          (anilistId != null && r.anilistId == anilistId) ||
          (tmdbId != null &&
              r.tmdbId == tmdbId &&
              r.tmdbIsTv == tmdbIsTv &&
              (season == null || r.season == null || r.season == season));
      if (sameTitle &&
          episodeNumber != null &&
          r.episodeNumber == episodeNumber) {
        candidates.add(r);
      }
    }
    for (final r in candidates) {
      if (await filePresent(r)) return r;
    }
    return null;
  }

  /// Join concurrent startup/Downloads refresh requests; existing media and
  /// app data never move. Missing metadata is recreated as explicit local files.
  Future<void> recoverLocalFiles() {
    if (!Platform.isWindows || _disposed) return Future.value();
    return _localRecoveryWork ??= _recoverLocalFiles().whenComplete(() {
      _localRecoveryWork = null;
    });
  }

  Future<void>? _thumbnailWork;

  /// Writes each show folder's portable manifest and PNG artwork. Frames for
  /// episodes without a thumbnail URL come from the bundled ffmpeg extractor.
  late final DownloadFolderSync _folderSync = DownloadFolderSync(
    extractFrame: (mediaPath) async => DesktopDownloadThumbnails().ensure(
      mediaPath,
      await writableAppSubdir('download-thumbnails'),
    ),
    // AniSkip times saved with each episode (also kept on this PC) so intros
    // and outros can be skipped when playing the download offline.
    lookupSkips: GetIt.I.isRegistered<SkipService>()
        ? (title, episode) => GetIt.I<SkipService>().skipTimes(
            title: title,
            episode: episode,
            // 0 = any length: the file's duration isn't known at this point.
            duration: Duration.zero,
          )
        : null,
    // Stop between steps once disposed, so no folder file is opened after
    // shutdown (an open handle would keep the download folder locked).
    canceled: () => _disposed,
  );
  bool _manifestUpgradeStarted = false;

  /// Records a finished download in its folder's manifest. Fire-and-forget:
  /// metadata problems are logged inside [DownloadFolderSync] and never affect
  /// the download itself.
  void _syncFolder(DownloadRecord record) {
    if (!Platform.isWindows || _disposed) return;
    // Once the manifest exists, also copy the show's saved details (all
    // episodes, Details fields, cover/banner/thumbnail images) into the
    // folder, so the downloaded show page looks like the online one offline,
    // even for downloads queued from the player or in bulk. Never throws.
    unawaited(
      _folderSync
          .onDone(record)
          .then(
            (_) => DownloadedShowDetails.mirrorSavedFor(
              record,
              all,
              // Disposed: do not open the details box or folder files.
              canceled: () => _disposed,
            ),
          ),
    );
  }

  /// Once per session, adds manifests to downloads made before they existed.
  /// Waits for startup to settle, runs one folder at a time, and only ever
  /// adds files inside `.zangetsu`.
  Future<void> _upgradeFolderManifests() async {
    if (_manifestUpgradeStarted || _disposed || !Platform.isWindows) return;
    _manifestUpgradeStarted = true;
    await Future<void>.delayed(const Duration(seconds: 20));
    if (_disposed) return;
    final added = await _folderSync.upgradeExisting(
      _records.values.where((r) => r.status == DownloadStatus.done).toList(),
    );
    if (added > 0) {
      AppLogger.instance.log(
        '[folder-manifest] added $added existing downloads',
      );
    }
  }

  /// Backfill one saved video at a time without blocking startup or transfers.
  /// A deleted/replaced record always wins over work that finishes later.
  Future<void> _backfillRecoveredThumbnails() async {
    final cache = await writableAppSubdir('download-thumbnails');
    final extractor = DesktopDownloadThumbnails();
    for (final snapshot in _records.values.toList()) {
      if (_disposed) return;
      if (!snapshot.recoveredFromDisk ||
          snapshot.status != DownloadStatus.done ||
          snapshot.filePath == null) {
        continue;
      }
      final existing = Uri.tryParse(snapshot.episodeThumbnail ?? '');
      if (existing?.scheme == 'file' && await File.fromUri(existing!).exists())
        continue;
      if (snapshot.episodeThumbnail?.isNotEmpty == true &&
          existing?.scheme != 'file')
        continue;
      final artwork = await extractor.ensure(snapshot.filePath!, cache);
      if (_disposed) return;
      final current = _records[snapshot.id];
      if (artwork == null ||
          current == null ||
          current.filePath != snapshot.filePath ||
          current.storageKey != snapshot.storageKey ||
          current.status != DownloadStatus.done) {
        continue;
      }
      final updated = current.copyWith(episodeThumbnail: artwork);
      await _box.put(updated.id, updated.toMap());
      if (_disposed || !identical(_records[updated.id], current)) continue;
      _records[updated.id] = updated;
      notifyListeners();
    }
  }

  /// Publish recovered entries durably before notifying the Windows library.
  Future<void> _recoverLocalFiles() async {
    try {
      final found = await _localRecovery.discover(
        roots: [
          if (_downloadPrefs.locationUri != null) _downloadPrefs.locationUri!,
          if (DesktopStorage.downloadsRoot != null)
            DesktopStorage.downloadsRoot!,
          if (DesktopStorage.previousRoot != null) DesktopStorage.previousRoot!,
        ],
        known: _records.values.toList(),
        canceled: () => _disposed,
      );
      for (final record in found) {
        if (_disposed) return;
        if (_records.containsKey(record.id)) continue;
        // Another transfer may have claimed this path while FFprobe was active.
        if (_records.values.any(
          (r) =>
              r.filePath != null &&
              _sameMediaPath(r.filePath!, record.filePath!),
        )) {
          continue;
        }
        await _box.put(record.id, record.toMap());
        if (_disposed) return;
        _records[record.id] = record;
      }
      if (!_disposed && found.isNotEmpty) notifyListeners();
      // Folders that carry a manifest are recognised by it, not by file name:
      // a show folder moved back under Videos rejoins the library with its
      // real identity and artwork. One level deep, inside the known roots only.
      for (final root in {
        if (_downloadPrefs.locationUri != null) _downloadPrefs.locationUri!,
        if (DesktopStorage.downloadsRoot != null) DesktopStorage.downloadsRoot!,
        if (DesktopStorage.previousRoot != null) DesktopStorage.previousRoot!,
      }) {
        final videos = Directory(p.join(root, 'Videos'));
        if (_disposed || !await videos.exists()) continue;
        await scanFolderForDownloads(
          videos.path,
          downloadRoot: root,
          maxDepth: 1,
        );
      }
      if (!_disposed && _thumbnailWork == null) {
        _thumbnailWork = _backfillRecoveredThumbnails()
            .catchError((Object _) {
              // Artwork is optional; a later library refresh can retry safely.
            })
            .whenComplete(() => _thumbnailWork = null);
        unawaited(_thumbnailWork);
      }
      unawaited(_upgradeFolderManifests());
    } catch (_) {
      // Recovery failure leaves existing records/files intact and can be retried.
      AppLogger.instance.log(
        '[download] Local media recovery could not finish',
        level: 'W',
      );
    }
  }

  /// Looks under [scanPath] for show folders that carry a Zangetsu manifest and
  /// brings them into the library.
  ///
  /// - An episode the library has never seen is added with the identity stored
  ///   in its manifest (title, ids, language, artwork, subtitles).
  /// - An episode the library knows under an old path, whose old file is gone,
  ///   is re-linked to its new location, so moving a folder keeps its record.
  /// - A file already in the library, or a copy of one whose original still
  ///   exists, is left alone.
  ///
  /// Reads and adds records only: it never moves, renames or deletes media.
  /// [downloadRoot] is recorded on new records (defaults to [scanPath]).
  Future<FolderScanResult> scanFolderForDownloads(
    String scanPath, {
    String? downloadRoot,
    int maxDepth = 3,
  }) async {
    if (!Platform.isWindows || _disposed) return const FolderScanResult();
    final root = downloadRoot ?? scanPath;
    final shows = await FolderManifestScanner().scan(
      Directory(scanPath),
      maxDepth: maxDepth,
      canceled: () => _disposed,
    );
    var added = 0, relinked = 0, skipped = 0;
    for (final show in shows) {
      final fresh = await FolderManifestScanner.recordsFor(
        show,
        downloadRoot: root,
      );
      for (final record in fresh) {
        if (_disposed) break;
        final path = record.filePath!;
        final same = _records.values
            .where(
              (r) => r.filePath != null && _sameMediaPath(r.filePath!, path),
            )
            .firstOrNull;
        if (same != null) {
          // Filename-based recovery may have added a bare record for this very
          // file. When the manifest knows the real provider, it is the better
          // description, so it takes that record's place.
          if (same.recoveredFromDisk && !record.recoveredFromDisk) {
            await _box.delete(same.id);
            _records.remove(same.id);
            await _box.put(record.id, record.toMap());
            _records[record.id] = record;
            added++;
          } else {
            skipped++;
          }
          continue;
        }
        final key = record.id.split(':').last;
        final known = _records.values
            .where(
              (r) =>
                  r.status == DownloadStatus.done &&
                  r.filePath != null &&
                  FolderManifestScanner.keyOf(r) == key,
            )
            .firstOrNull;
        if (known != null) {
          // Same download, different place. Only follow it when the old file is
          // really gone, so a copy never steals a record from its original.
          if (await File(known.filePath!).exists()) {
            skipped++;
            continue;
          }
          final moved = known.copyWith(
            filePath: () => path,
            downloadRoot: root,
            subtitles: record.subtitles.isEmpty ? null : record.subtitles,
            episodeThumbnail: record.episodeThumbnail ?? known.episodeThumbnail,
          );
          await _box.put(moved.id, moved.toMap());
          _records[moved.id] = moved;
          relinked++;
          continue;
        }
        if (_records.containsKey(record.id)) {
          skipped++;
          continue;
        }
        await _box.put(record.id, record.toMap());
        _records[record.id] = record;
        added++;
      }
    }
    final result = FolderScanResult(
      folders: shows.length,
      added: added,
      relinked: relinked,
      skipped: skipped,
    );
    if (result.changedLibrary && !_disposed) notifyListeners();
    return result;
  }

  /// True when a finished record's file is still on disk and playable.
  /// Same leniency as [pruneMissing]: a content:// URI that can't be checked
  /// counts as present, so a transient SAF failure never reads as deleted.
  /// Read-only: never prunes, moves, or rewrites anything.
  Future<bool> filePresent(DownloadRecord rec) async {
    if (rec.status != DownloadStatus.done) return false;
    final fp = rec.filePath;
    if (fp == null || fp.isEmpty) return false;
    try {
      if (isUriPath(fp)) return await _documentExists(fp);
      return await File(fp).exists();
    } catch (_) {
      return false;
    }
  }

  // ── Enqueue ───────────────────────────────────────────────────────────────

  /// Real sources the viewer picked links from, by record id, waiting for the
  /// next enqueue of that record to store them (see
  /// [DownloadRecord.resolveSourceId]). Kept off the enqueue signatures so
  /// existing overrides of those methods stay valid.
  final Map<String, String> _resolveSourceHints = {};

  /// Windows download dialogs call this right before enqueueing a catalogue
  /// (`zm`) episode whose links came from [resolveSourceId], so later
  /// re-resolves ask that same source (falling back to the sweep).
  void hintResolveSource({
    required String sourceId,
    required String showId,
    required Iterable<String> episodeIds,
    required String category,
    required String resolveSourceId,
  }) {
    for (final id in episodeIds) {
      _resolveSourceHints[_idFor(sourceId, showId, id, category: category)] =
          resolveSourceId;
    }
  }

  /// Record ids whose next [enqueueSource] is a link the viewer picked by
  /// hand (Windows single-episode dialog): its saved server preference is
  /// marked exact, so retries stay on that server and never sweep to another
  /// source. A hint like [_resolveSourceHints], so overrides of
  /// [enqueueSource] keep compiling.
  final Set<String> _pinnedServerHints = {};

  /// Windows single download dialog: pin the next [enqueueSource] of this
  /// episode to the exact server (and SUB/DUB kind) the viewer picked.
  void hintPinnedServer({
    required String sourceId,
    required String showId,
    required String episodeId,
    required String category,
  }) {
    _pinnedServerHints.add(
      _idFor(sourceId, showId, episodeId, category: category),
    );
  }

  /// Persist a [DownloadStatus.queued] record for each episode, then resolve +
  /// enqueue them in the background. Safe to not await.
  Future<void> enqueueEpisodes({
    required String sourceId,
    required String showId,
    required String showTitle,
    String? cover,
    Map<String, String>? coverHeaders,
    required String showUrl,
    required String category,
    required String quality,
    required List<Episode> episodes,
    DownloadServerPreference? serverPreference,
    required int nowMs,
    int? malId,
    int? anilistId,
    int? tmdbId,
    bool tmdbIsTv = false,
    String? imdbId,
  }) async {
    if (!await _downloadPrefs.ensureDesktopFolder()) return;
    // Best-effort notification permission so the progress notification shows.
    try {
      await Permission.notification.request();
    } catch (_) {}

    // First-episode-first: dispatch in (season, number) order so E1 resolves +
    // starts before later episodes, regardless of selection order upstream.
    // The HLS queue and MP4 queue are both FIFO, so dispatch order is start
    // order. ponytail: sort here, not in every caller.
    final ordered = [...episodes]
      ..sort((a, b) {
        final s = (a.season ?? 0).compareTo(b.season ?? 0);
        return s != 0 ? s : (a.number ?? 0).compareTo(b.number ?? 0);
      });
    final pending = <DownloadRecord>[];
    for (final ep in ordered) {
      final id = _idFor(sourceId, showId, ep.id, category: category);
      // Taken up front so a skipped (active/done) episode cannot leave a stale
      // source hint behind for a later, unrelated enqueue of the same id.
      final resolveHint = _resolveSourceHints.remove(id);
      if (_records[id]?.isActive == true) continue;
      if (Platform.isWindows && !await _waitForFinalization(id)) return;
      final existing = _records[id];
      // Skip ones already done or in flight.
      if (existing?.isActive == true) continue;
      if (existing?.status == DownloadStatus.done) {
        final present = !Platform.isWindows || await filePresent(existing!);
        if (_disposed) return;
        // A file stat must not revive a user-canceled/replaced generation.
        if (!identical(_records[id], existing) || present) continue;
      }
      final rec = DownloadRecord(
        id: id,
        sourceId: sourceId,
        showId: showId,
        showTitle: showTitle,
        cover: cover,
        coverHeaders: coverHeaders,
        showUrl: showUrl,
        episodeId: ep.id,
        episodeUrl: ep.url,
        episodeNumber: ep.number,
        season: ep.season,
        episodeSeason: ep.season,
        storageKey: Platform.isWindows ? _randomNonce() : '',
        downloadRoot: Platform.isWindows ? _downloadPrefs.locationUri : null,
        episodeTitle: ep.title,
        episodeThumbnail: ep.thumbnail,
        category: category,
        quality: quality,
        serverPreference: serverPreference,
        resolveSourceId: resolveHint,
        retainedMediaPaths: {
          ...?existing?.retainedMediaPaths,
          if (existing?.filePath != null) existing!.filePath!,
          if (existing?.supersededPath != null) existing!.supersededPath!,
        }.toList(),
        malId: malId,
        anilistId: anilistId,
        tmdbId: tmdbId,
        tmdbIsTv: tmdbIsTv,
        imdbId: imdbId,
        autoResumePending: Platform.isWindows,
        createdAt: nowMs,
      );
      _put(rec);
      pending.add(rec);
    }
    if (Platform.isWindows) {
      await _box.putAll({
        for (final record in pending) record.id: record.toMap(),
      });
    }
    if (_disposed) return;
    notifyListeners();

    for (final rec in pending) {
      if (Platform.isWindows &&
          (!_ownsDownloadGeneration(rec) ||
              _records[rec.id]?.status == DownloadStatus.paused)) {
        continue;
      }
      await _resolveAndEnqueue(rec);
    }
  }

  /// Enqueue a single episode against an ALREADY-CHOSEN source (the CloudStream
  /// "pick a server" flow) — no re-resolution, so the exact url + headers the
  /// player would stream are what we download.
  Future<void> enqueueSource({
    required String sourceId,
    required String showId,
    required String showTitle,
    String? cover,
    Map<String, String>? coverHeaders,
    required String showUrl,
    required String category,
    required Episode episode,
    required VideoSource source,
    required String qualityLabel,
    required int nowMs,
    int? malId,
    int? anilistId,
    int? tmdbId,
    bool tmdbIsTv = false,
    String? imdbId,
    List<VideoSource> fallbacks = const [],
  }) async {
    // Hints are consumed up front so an early return below cannot leave them
    // to a later, unrelated enqueue of the same episode.
    final hintId = _idFor(sourceId, showId, episode.id, category: category);
    final pinned = _pinnedServerHints.remove(hintId);
    final resolveHint = _resolveSourceHints.remove(hintId);
    if (!await _downloadPrefs.ensureDesktopFolder()) return;
    try {
      await Permission.notification.request();
    } catch (_) {}
    // Carry the outgoing file on the new record so it survives a restart —
    // in memory it was lost if the app died mid re-download, stranding the old
    // file for good. A previous supersededPath wins if this record never got a
    // file of its own (a re-download that failed, then was retried).
    if (_records[_idFor(sourceId, showId, episode.id, category: category)]
            ?.isActive ==
        true) {
      return;
    }
    if (Platform.isWindows &&
        !await _waitForFinalization(
          _idFor(sourceId, showId, episode.id, category: category),
        )) {
      return;
    }
    final replacing =
        _records[_idFor(sourceId, showId, episode.id, category: category)];
    // Repeated bulk/server clicks must not replace an already-owned transfer.
    if (replacing?.isActive == true) return;
    final outgoing = (replacing?.filePath?.isNotEmpty ?? false)
        ? replacing!.filePath
        : replacing?.supersededPath;
    final rec = DownloadRecord(
      id: _idFor(sourceId, showId, episode.id, category: category),
      sourceId: sourceId,
      showId: showId,
      showTitle: showTitle,
      cover: cover,
      coverHeaders: coverHeaders,
      showUrl: showUrl,
      episodeId: episode.id,
      episodeUrl: episode.url,
      episodeNumber: episode.number,
      season: episode.season,
      episodeSeason: episode.season,
      storageKey: Platform.isWindows ? _randomNonce() : '',
      downloadRoot: Platform.isWindows ? _downloadPrefs.locationUri : null,
      episodeTitle: episode.title,
      episodeThumbnail: episode.thumbnail,
      category: category,
      quality: qualityLabel,
      // Server name + SUB/DUB kind of the picked link; exact when the Windows
      // dialog pinned it (see hintPinnedServer).
      serverPreference: DownloadServerPreference.fromSource(
        source,
        exact: pinned,
      ),
      resolveSourceId: resolveHint,
      malId: malId,
      anilistId: anilistId,
      tmdbId: tmdbId,
      tmdbIsTv: tmdbIsTv,
      imdbId: imdbId,
      supersededPath: outgoing,
      retainedMediaPaths: {
        ...?replacing?.retainedMediaPaths,
        if (replacing?.supersededPath != null &&
            replacing!.supersededPath != outgoing)
          replacing.supersededPath!,
      }.toList(),
      createdAt: nowMs,
    );
    _put(rec);
    notifyListeners();
    // The user's chosen source first, then the other mirrors as fallback (so a
    // dead mirror auto-advances instead of just failing).
    if (!Platform.isWindows) {
      // Phone and TV keep upstream's order: the picked source, every mirror.
      _candidates[rec.id] = [
        source,
        ...fallbacks.where((s) => s.url != source.url),
      ];
      await _enqueueTaskFor(rec, source);
      return;
    }
    final eligible = rec.serverPreference!.prioritize(
      sourcesForDownloadCategory([
        source,
        ...fallbacks.where((s) => s.url != source.url),
      ], category),
    );
    if (eligible.isEmpty) {
      _put(
        rec.copyWith(
          status: DownloadStatus.unsupported,
          error: () =>
              'The selected $category audio is unavailable from this source',
        ),
      );
      notifyListeners();
      return;
    }
    _candidates[rec.id] = eligible;
    await _enqueueTaskFor(rec, eligible.first);
  }

  /// Resolve saved jobs independently of whatever cut the detail page last used.
  /// The concrete metadata API accepts the cut without widening every catalogue
  /// implementation; ordinary source episode URLs already identify their cut.
  Future<List<VideoSource>> _sourcesForSavedCategory(DownloadRecord rec) {
    final metadata = _repo is MetadataRepository
        ? _repo
        : ZmodeIds.isZ(rec.episodeUrl) &&
              GetIt.I.isRegistered<MetadataRepository>()
        ? GetIt.I<MetadataRepository>()
        : null;
    final picked = rec.resolveSourceId;
    if (metadata != null && picked != null && ZmodeIds.isZ(rec.episodeUrl)) {
      // The viewer picked (or Auto Resolve settled on) this source in the
      // download dialog: ask only it, the same way the dialog did.
      // metadata.sources would sweep to whatever other source answers when
      // this one is slow or empty, downloading a different show/episode.
      // Bounded, so a hung source fails the job visibly (Retry) instead.
      return metadata.playbackResolver
          .attemptForDownload(rec.episodeUrl, picked, category: rec.category)
          .timeout(const Duration(seconds: 90))
          .then((hit) => hit?.streams ?? const <VideoSource>[]);
    }
    return metadata != null
        ? metadata.sources(
            rec.episodeUrl,
            // The source the viewer picked links from, when one was saved.
            sourceId: rec.resolveSourceId ?? rec.sourceId,
            category: rec.category,
          )
        : _repo.sources(rec.episodeUrl, sourceId: rec.sourceId);
  }

  /// Audio language is a constraint; server and quality only rank eligible links.
  List<VideoSource> _rankedForRecord(
    DownloadRecord rec,
    List<VideoSource> sources,
  ) {
    // Windows: a batch the viewer pointed at a DASH server ("MovieBox
    // (Original) DASH") downloads that server through the bundled engine.
    // Auto and every other server keep the old order, where DASH is skipped.
    return rankForRecord(
      rec,
      sources,
      desktopDash: Platform.isWindows && _dashDownloader.available,
    );
  }

  /// The ranking behind [_rankedForRecord], free of platform checks so it
  /// can be tested. [desktopDash] says this build can save DASH (Windows
  /// with the bundled engine). Without a DASH pin it is the old order:
  /// non-DASH links by quality, then the server preference.
  @visibleForTesting
  static List<VideoSource> rankForRecord(
    DownloadRecord rec,
    List<VideoSource> sources, {
    required bool desktopDash,
  }) {
    final dash = desktopDash ? _dashRankedForRecord(rec, sources) : null;
    if (dash != null) return dash;
    final byQuality = _ranked(sources, rec.quality, category: rec.category);
    return rec.serverPreference?.prioritize(byQuality) ?? byQuality;
  }

  /// The DASH links of the server [rec] was pinned to, when that server is a
  /// DASH one; null otherwise (the caller then keeps its normal, DASH-free
  /// ranking). The other links stay behind them as fallbacks. Encrypted
  /// (DRM) DASH never counts: ffmpeg would copy the locked tracks into a
  /// file that cannot play.
  static List<VideoSource>? _dashRankedForRecord(
    DownloadRecord rec,
    List<VideoSource> sources,
  ) {
    final pref = rec.serverPreference;
    if (pref == null || pref.label.isEmpty) return null;
    final picked = pref.label.toLowerCase();
    final byCategory = sourcesForDownloadCategory(sources, rec.category);
    // Only clear (non-DRM) DASH links carrying the picked server's name.
    final dashOfPick = pref
        .prioritize(byCategory.where((s) => isDash(s) && !s.isDrm).toList())
        .where((s) => downloadServerName(s).toLowerCase() == picked)
        .toList();
    if (dashOfPick.isEmpty) return null;
    final rest = _ranked(sources, rec.quality, category: rec.category);
    return [...dashOfPick, ...pref.prioritize(rest)];
  }

  /// Saves DASH streams on Windows (bundled ffmpeg). Made on first use.
  late final DesktopDashDownloader _dashDownloader = DesktopDashDownloader(
    dio: _dio,
    // Offline time is not a stall, and a run the network ended starts again.
    networkDown: () => networkOffline(),
    waitForNetwork: () => waitForNetwork(),
  );

  /// True when [source] is clear (non-DRM) DASH and this Windows build can
  /// download it. Encrypted DASH keeps the old path, which refuses it.
  bool _usesDesktopDash(VideoSource source) =>
      Platform.isWindows &&
      isDash(source) &&
      !source.isDrm &&
      _dashDownloader.available;

  /// Source resolution must not revive a paused, replaced or disposed Windows job.
  bool _resolutionRetired(DownloadRecord rec) => Platform.isWindows
      ? !_ownsDownloadGeneration(rec) ||
            _records[rec.id]?.status == DownloadStatus.paused
      : _isCanceled(rec.id);

  /// Resolve a source for [rec] (batch path) then enqueue it, keeping the rest
  /// as fallback mirrors.
  Future<void> _resolveAndEnqueue(DownloadRecord rec) async {
    _put(rec.copyWith(status: DownloadStatus.resolving));
    notifyListeners();
    try {
      // Windows resolves the saved cut (and any source the viewer picked);
      // phone and TV keep asking the record's own source.
      final sources = Platform.isWindows
          ? await _sourcesForSavedCategory(rec)
          : await _repo.sources(rec.episodeUrl, sourceId: rec.sourceId);
      if (_resolutionRetired(rec)) return; // canceled while resolving
      var ranked = Platform.isWindows
          ? _rankedForRecord(rec, sources)
          : _ranked(sources, rec.quality, category: rec.category);
      if (ranked.isEmpty) {
        // Windows, network down: an empty answer is the drop, not a stream
        // the app cannot save. Wait for the network and resolve again.
        if (Platform.isWindows && networkOffline()) {
          await _queueNetworkWait(rec);
          return;
        }
        // Everything this source offers is a manifest. Another source may
        // serve real files — that is worth trying before saying no.
        if (await _tryAnotherSource(rec) || _resolutionRetired(rec)) return;
        AppLogger.instance.log(
          '[download] no downloadable source — ${rec.showTitle} · '
          '${rec.episodeTitle} (${sources.length} source(s), all DASH/unusable)',
          level: 'E',
        );
        _put(
          rec.copyWith(
            status: DownloadStatus.unsupported,
            error: () =>
                'No downloadable stream for the selected ${rec.category} audio',
          ),
        );
        notifyListeners();
        return;
      }
      // Windows: go back to the server the saved HLS progress came from, so
      // a network wait or a link refresh carries on there instead of
      // restarting on the first server of the list.
      if (Platform.isWindows) {
        ranked = await _preferSavedHlsSource(rec, ranked);
      }
      if (_resolutionRetired(rec)) return;
      _candidates[rec.id] = ranked;
      await _enqueueTaskFor(rec, ranked.first);
    } catch (e) {
      if (_resolutionRetired(rec)) return;
      if (Platform.isWindows &&
          e is DioException &&
          e.response?.statusCode == 429) {
        final response = e.response!;
        await _rememberDownloadHostCooldown(
          response.realUri,
          response.headers.value('retry-after'),
        );
        await _queueHostRetry(rec, response.realUri, received429: true);
        return;
      }
      // Windows: the lookup failed because the connection did. Try again
      // later (sooner on reconnect) rather than fail the row; capped so a
      // provider that is really down still fails visibly.
      if (Platform.isWindows && (networkOffline() || isNetworkFailure(e))) {
        final strikes = (_networkStrikes[rec.id] ?? 0) + 1;
        _networkStrikes[rec.id] = strikes;
        if (networkOffline() || strikes <= _networkStrikeLimit) {
          AppLogger.instance.log(
            '[download] resolve network-wait — ${rec.showTitle} · '
            '${rec.episodeTitle}',
            level: 'W',
          );
          await _queueNetworkWait(rec);
          return;
        }
      }
      AppLogger.instance.log(
        'download resolve failed (${rec.showTitle}): $e',
        level: 'E',
      );
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () => 'Resolve failed',
        ),
      );
      notifyListeners();
    }
  }

  /// Advance [rec] to its next fallback mirror. Returns true if one was
  /// enqueued or the record was canceled, false when mirrors are exhausted.
  Future<bool> _tryNext(DownloadRecord rec) async {
    if (_isCanceled(rec.id)) return true;
    // Windows: with the network down every mirror fails at once, so moving
    // on would burn through all of them in seconds and fail the row. Wait
    // for the network instead, then resolve the episode again.
    if (Platform.isWindows && !rec.isTorrent && networkOffline()) {
      await _queueNetworkWait(rec);
      return true;
    }
    final cands = _candidates[rec.id];
    if (cands != null && cands.length > 1) {
      cands.removeAt(0); // drop the one that just failed
      if (cands.isNotEmpty) {
        _put(rec.copyWith(status: DownloadStatus.resolving, progress: 0));
        notifyListeners();
        await _enqueueTaskFor(rec, cands.first);
        return true;
      }
    }
    // Mirrors exhausted. They all came from ONE source, so a source that is
    // undownloadable is undownloadable on every server it offers — AnimePahe
    // serves DASH from all of them. Ask the catalogue for another source
    // before giving up.
    final found = await _tryAnotherSource(rec);
    return found || _isCanceled(rec.id);
  }

  /// Records currently mid-sweep, so a record can't start a second one for
  /// itself while the first is still running.
  final Set<String> _sweeping = {};

  /// Find a source that can actually produce a file, in ONE sweep.
  ///
  /// Auto Resolve already walks every candidate in priority order; this hands
  /// it the extra condition downloading needs, so it keeps going past a source
  /// whose streams are all manifests instead of settling on it. One sweep, not
  /// one sweep per rejected source — that was quadratic and froze the app.
  Future<bool> _tryAnotherSource(DownloadRecord rec) async {
    if (!ZmodeIds.isZ(rec.episodeUrl)) {
      return false; // only the catalogue sweeps
    }
    if (!GetIt.I.isRegistered<MetadataRepository>()) return false;
    // A job tied to a source the viewer picked (or to a hand-picked server)
    // must not silently switch sources: that is how a download came back as
    // a different show or episode. It fails visibly instead.
    // Windows only; phone and TV keep upstream's sweep for every job.
    if (Platform.isWindows &&
        (rec.resolveSourceId != null || rec.serverPreference?.exact == true)) {
      return false;
    }
    if (_sweeping.contains(rec.id)) {
      return false; // already looking for this one
    }
    _sweeping.add(rec.id);
    try {
      final next = await GetIt.I<MetadataRepository>().sourcesWhere(
        rec.episodeUrl,
        Platform.isWindows
            ? (streams) => _rankedForRecord(rec, streams).isNotEmpty
            : (streams) => sourcesForDownloadCategory(
                streams,
                rec.category,
              ).any((s) => !isDash(s)),
        category: Platform.isWindows ? rec.category : null,
      );
      if (_isCanceled(rec.id)) return true;
      final byQuality = _ranked(
        next.streams,
        rec.quality,
        category: rec.category,
      );
      final ranked = Platform.isWindows
          ? rec.serverPreference?.prioritize(byQuality) ?? byQuality
          : byQuality;
      if (ranked.isEmpty) return false;
      AppLogger.instance.log(
        '[download] ${rec.showTitle} · ${rec.episodeTitle}: swept past the '
        'undownloadable sources to ${next.sourceId}',
      );
      _candidates[rec.id] = ranked;
      _put(rec.copyWith(status: DownloadStatus.resolving, progress: 0));
      notifyListeners();
      await _enqueueTaskFor(rec, ranked.first);
      return true;
    } catch (e) {
      if (_isCanceled(rec.id)) return true;
      AppLogger.instance.log(
        'download: no downloadable source for ${rec.showTitle}: $e',
        level: 'E',
      );
      return false;
    } finally {
      _sweeping.remove(rec.id);
    }
  }

  /// Start [rec] from a concrete [source] — HLS via the in-app segment
  /// downloader, everything else via background_downloader.
  /// Desktop HLS and direct-file transfers share one capacity pool. Mobile
  /// retains its background-service queues and torrents their own scheduler.
  /// Snapshot barrier for source re-resolution already dispatched by timers.
  @visibleForTesting
  Future<void> get automaticRetryWorkCompleted => _automaticRetryWork;

  /// Save pending intent before arming any retry; never persist signed URLs.
  Future<bool> _queueHostRetry(
    DownloadRecord snapshot,
    Uri uri, {
    required bool received429,
  }) async {
    if (!_ownsDownloadGeneration(snapshot)) return false;
    final current = _records[snapshot.id]!;
    if (uri.host.isEmpty || !const ['http', 'https'].contains(uri.scheme))
      return false;
    final now = _retryScheduler.now();
    final count = current.retryCount + (received429 ? 1 : 0);
    var deadline = _downloadPrefs.hostCooldownUntil(uri, now: now);
    if (received429) {
      final exponent = (count - 1).clamp(0, 7).toInt();
      final fallback = now.add(
        Duration(seconds: min(3600, 30 * (1 << exponent))),
      );
      if (deadline == null || deadline.isBefore(fallback)) deadline = fallback;
      // Extend the host deadline only for a real429, never for a queued follower.
      await _rememberDownloadHostCooldown(
        uri,
        ((deadline.difference(now).inMilliseconds + 999) ~/ 1000).toString(),
      );
    }
    deadline ??= current.retryAt == null
        ? now.add(const Duration(seconds: 30))
        : DateTime.fromMillisecondsSinceEpoch(current.retryAt!, isUtc: true);
    if (!_ownsDownloadGeneration(snapshot) ||
        _records[snapshot.id]?.status == DownloadStatus.paused) {
      return false;
    }
    final waiting = _records[snapshot.id]!.copyWith(
      status: DownloadStatus.queued,
      retryAt: () => deadline!.millisecondsSinceEpoch,
      retryHost: () => uri.host.toLowerCase(),
      retryCount: count,
      autoResumePending: true,
      error: () => 'Source is rate limiting downloads (429). Waiting to retry.',
    );
    _tasks.remove(waiting.id);
    _records[waiting.id] = waiting;
    try {
      await _box.put(waiting.id, waiting.toMap());
    } catch (_) {
      if (_ownsDownloadGeneration(waiting)) {
        _records[waiting.id] = waiting.copyWith(
          status: DownloadStatus.failed,
          error: () =>
              'Could not save the delayed download. Check storage and retry.',
        );
        notifyListeners();
      }
      return false;
    }
    if (!_ownsDownloadGeneration(waiting) ||
        _records[waiting.id]?.status != DownloadStatus.queued) {
      return false;
    }
    _armPendingRetry(_records[waiting.id]!);
    notifyListeners();
    return true;
  }

  /// Keep pending jobs dormant until both their saved and shared host wait ends.
  void _armPendingRetry(DownloadRecord record) {
    if (_disposed ||
        !record.autoResumePending ||
        record.status != DownloadStatus.queued)
      return;
    if (_tasks.containsKey(record.id) ||
        (record.retryAt == null && _desktopSlots.contains(record.id))) {
      return;
    }
    var deadline = record.retryAt == null
        ? _retryScheduler.now()
        : DateTime.fromMillisecondsSinceEpoch(record.retryAt!, isUtc: true);
    if (record.retryHost != null && record.retryHost!.isNotEmpty) {
      final host = _downloadPrefs.hostCooldownUntil(
        Uri(scheme: 'https', host: record.retryHost),
        now: _retryScheduler.now(),
      );
      if (host != null && host.isAfter(deadline)) deadline = host;
    }
    _retryScheduler.schedule(record.id, record.storageKey, deadline, () {
      // Fresh source resolution is serialized, like the original batch loop;
      // dozens of expired timers must not burst at a provider simultaneously.
      _automaticRetryWork = _automaticRetryWork
          .then((_) async {
            final current = _records[record.id];
            if (!_ownsDownloadGeneration(record) ||
                current?.status != DownloadStatus.queued)
              return;
            final host = current!.retryHost == null
                ? null
                : _downloadPrefs.hostCooldownUntil(
                    Uri(scheme: 'https', host: current.retryHost),
                    now: _retryScheduler.now(),
                  );
            if (host != null) {
              await _queueHostRetry(
                current,
                Uri(scheme: 'https', host: current.retryHost),
                received429: false,
              );
              return;
            }
            final ready = current.copyWith(
              retryAt: () => null,
              retryHost: () => null,
              error: () => null,
            );
            _put(ready);
            await _resolveAndEnqueue(ready);
          })
          .catchError((Object _) {
            if (!_ownsDownloadGeneration(record)) return;
            _put(
              _records[record.id]!.copyWith(
                status: DownloadStatus.failed,
                error: () =>
                    'The pending download could not resume. Retry later.',
              ),
            );
            notifyListeners();
          });
    });
  }

  /// Keep Windows transfers off a rate-limited host without occupying a slot.
  /// Pending jobs hold no lease; pause/cancel invalidates their timer.
  Future<bool> _hostCooldownBlocks(DownloadRecord rec, String url) async {
    final uri = Uri.tryParse(url);
    final deadline = uri == null
        ? null
        : _downloadPrefs.hostCooldownUntil(uri, now: _retryScheduler.now());
    if (deadline == null) return false;
    await _queueHostRetry(rec, uri!, received429: false);
    return true;
  }

  Future<void> _enqueueTaskFor(DownloadRecord rec, VideoSource source) async {
    if (_disposed) return;
    if (!Platform.isWindows || isTorrentSource(source)) {
      return _enqueueTaskNow(rec, source);
    }
    await _awaitDesktopRecovery();
    // Recovery can settle after route/service replacement disposed this owner.
    if (_disposed || _isCanceled(rec.id)) return;
    // Paused while its source was resolving (dl-6): stay paused.
    if (_pausedByUser(rec.id)) return;
    if (_desktopSlots.contains(rec.id)) {
      final retiring = _foregroundHlsAttempts[rec.id];
      if (retiring != null &&
          retiring.storageKey != rec.storageKey &&
          _deferredHlsReplacements[rec.id] != rec.storageKey) {
        _deferredHlsReplacements[rec.id] = rec.storageKey;
        final work = _enqueueAfterHlsRetirement(rec, source, retiring.done);
        _foregroundHlsWork.add(work);
        unawaited(work.whenComplete(() => _foregroundHlsWork.remove(work)));
      }
      return;
    }
    if (await _hostCooldownBlocks(rec, source.url)) return;
    _tasks.remove(rec.id);
    _put(rec.copyWith(status: DownloadStatus.queued));
    notifyListeners();
    final lease = await _acquireSlot(rec.id);
    if (lease == null) return;
    if (_disposed || _isCanceled(rec.id)) {
      lease.release();
      return;
    }
    // A preceding transfer may have received429 while this job waited in FIFO.
    if (await _hostCooldownBlocks(rec, source.url)) {
      lease.release();
      return;
    }
    // Paused after the slot was granted but before the transfer started
    // (dl-6): hand the slot back instead of starting over the pause.
    if (_pausedByUser(rec.id)) {
      lease.release();
      return;
    }
    // DASH (Windows) uses the same detached-worker bookkeeping as HLS: an
    // in-process transfer that holds the lease until it ends.
    final dash = _usesDesktopDash(source);
    if (_isHls(source) || dash) {
      _scheduleSubtitles(rec, source);
      // Scheduling returns now, allowing a bulk operation to queue its other
      // episodes. The lease lasts until the actual HLS transfer finishes.
      final transfer = dash
          ? _startDashDownload(rec, source, lease: lease)
          : _startHlsDownload(rec, source, lease: lease);
      final work = transfer
          .whenComplete(lease.release)
          .catchError((Object error) {
            // Cleanup/storage failures must finish this detached operation too.
            if (!_ownsDownloadGeneration(rec)) return;
            _put(
              rec.copyWith(
                status: DownloadStatus.failed,
                error: () => 'Download could not finish: $error',
              ),
            );
            notifyListeners();
          });
      _foregroundHlsAttempts[rec.id] = (storageKey: rec.storageKey, done: work);
      _foregroundHlsWork.add(work);
      unawaited(
        work.whenComplete(() {
          _foregroundHlsWork.remove(work);
          if (identical(_foregroundHlsAttempts[rec.id]?.done, work)) {
            _foregroundHlsAttempts.remove(rec.id);
          }
        }),
      );
      return;
    }
    try {
      await _enqueueTaskNow(rec, source);
      // The platform status callback releases the direct-file lease.
    } catch (_) {
      lease.release();
      rethrow;
    }
  }

  /// A replacement keeps its place without stealing a retiring HLS lease.
  /// Recheck generation after the old worker settles so cancel/delete/dispose
  /// cannot restart a job and repeated same-ID retries cannot duplicate it.
  Future<void> _enqueueAfterHlsRetirement(
    DownloadRecord rec,
    VideoSource source,
    Future<void> retired,
  ) async {
    try {
      await retired;
      if (!_ownsDownloadGeneration(rec) ||
          _deferredHlsReplacements[rec.id] != rec.storageKey) {
        return;
      }
      await _enqueueTaskFor(rec, source);
    } catch (_) {
      if (!_ownsDownloadGeneration(rec)) return;
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () => 'The replacement download could not start. Retry later.',
        ),
      );
      notifyListeners();
    } finally {
      if (_deferredHlsReplacements[rec.id] == rec.storageKey) {
        _deferredHlsReplacements.remove(rec.id);
      }
    }
  }

  Future<void> _enqueueTaskNow(DownloadRecord rec, VideoSource source) async {
    if (_isCanceled(rec.id)) return; // don't (re)start a canceled download
    // Save any soft subtitles this source advertises, in parallel with the
    // video (they're tiny and best-effort — never block or fail the download).
    _scheduleSubtitles(rec, source);
    if (_isHls(source)) {
      await _startHlsDownload(rec, source);
      return;
    }
    if (isTorrentSource(source)) {
      await _startTorrentDownload(rec, source);
      return;
    }
    if (Platform.isWindows && _directDiscards.containsKey(rec.id)) {
      // An older attempt's leftovers are still being removed; its chunk
      // names equal this attempt's, so start only once that is done.
      await _awaitDirectDiscard(rec.id);
      if (_isCanceled(rec.id) || _disposed) {
        _desktopSlots.release(rec.id);
        return;
      }
    }
    final filename = '${_mediaFileStem(rec)}${_ext(source.url)}';
    final displayName =
        '${rec.showTitle} · E${rec.episodeNumber?.toInt() ?? ''}';
    final headers = source.headers ?? const <String, String>{};
    // Flaky file hosts (4khdhub's HubCloud/gamerxyt CDN) drop the connection
    // mid-transfer. retries + allowPause let background_downloader RESUME from
    // the partial (the host supports range — mpv can seek it) on each drop
    // instead of restarting from 0. waitingToRetry / negative retry-progress
    // are already handled in _onUpdate, so this only adds resilience.
    // A picked SAF folder (content://) streams straight into that tree. A
    // detected drive (a plain volume path) or the default both download to
    // app-docs first — _finish then moves a drive download onto the volume.
    // A picked SAF folder (content://) streams straight into that tree, which
    // would put the file in public storage. keepPrivate overrides that: stream
    // to app-docs like the default, and never move it out.
    final safUri =
        videoDestination(
              keepPrivate: _downloadPrefs.keepPrivate,
              locationUri: _downloadPrefs.locationUri,
            ) ==
            VideoDestination.safTree
        ? _downloadPrefs.locationUri
        : null;
    final attempt = Platform.isWindows ? _nativeAttemptToken() : '';
    DownloadTask task = safUri != null
        // Custom SAF folder: stream straight into the user's picked directory
        // (the file ends up as a content:// URI — see _finish). No post-move.
        ? UriDownloadTask(
            taskId: rec.id,
            metaData: attempt,
            url: source.url,
            filename: filename,
            headers: headers,
            directoryUri: Uri.parse(safUri),
            updates: Updates.statusAndProgress,
            retries: 5,
            allowPause: true,
            displayName: displayName,
          )
        : DownloadTask(
            taskId: rec.id,
            metaData: attempt,
            url: source.url,
            filename: filename,
            headers: headers,
            directory: Platform.isWindows
                ? _windowsVideoDirectory(rec)
                : '$_sharedDir/${_safe(rec.showTitle)}',
            baseDirectory: Platform.isWindows
                ? BaseDirectory.root
                : BaseDirectory.applicationDocuments,
            updates: Updates.statusAndProgress,
            // Windows: the engine's most (10). A weak connection drops often,
            // and each engine retry is cheaper than the app's own wait.
            retries: Platform.isWindows ? 10 : 5,
            allowPause: true,
            displayName: displayName,
          );
    if (Platform.isWindows && !_singleConnectionIds.contains(rec.id)) {
      Uri? probeLimitedHost;
      final connections = await directFileConnections(
        _dio,
        source.url,
        headers,
        _downloadPrefs.connectionsPerDownload,
        onRateLimited: (uri, retryAfter) async {
          probeLimitedHost = uri;
          await _rememberDownloadHostCooldown(uri, retryAfter);
        },
      );
      if (_isCanceled(rec.id) || _disposed) {
        _desktopSlots.release(rec.id);
        return;
      }
      if (connections == 0) {
        await _queueHostRetry(
          rec,
          probeLimitedHost ?? Uri.parse(source.url),
          received429: true,
        );
        _desktopSlots.release(rec.id);
        return;
      }
      // Another worker can discover a shared host limit while the probe waits.
      if (await _hostCooldownBlocks(rec, source.url)) {
        _desktopSlots.release(rec.id);
        return;
      }
      if (connections > 1) {
        task = ParallelDownloadTask(
          taskId: task.taskId,
          metaData: task.metaData,
          creationTime: task.creationTime,
          url: task.url,
          filename: task.filename,
          headers: task.headers,
          directory: task.directory,
          baseDirectory: task.baseDirectory,
          updates: task.updates,
          retries: task.retries,
          allowPause: task.allowPause,
          displayName: task.displayName,
          chunks: connections,
        );
      }
    }
    _tasks[rec.id] = task;
    // Mark it waiting ("Queued"); the queue enqueues it when a parallel slot is
    // free (→ enqueued/running in _onUpdate). Start failures come back via
    // _mp4Queue.enqueueErrors + _onUpdate's failed case.
    // The subtitle fetch started above may already have listed its files
    // while the discard / probe were awaited, so write from the live record.
    _put(
      _liveGeneration(rec).copyWith(status: DownloadStatus.queued, progress: 0),
    );
    notifyListeners();
    if (Platform.isWindows) {
      // The shared desktop lease already limits HLS and native files together;
      // a second MP4-only queue would introduce unrelated capacity accounting.
      if (!await _fileDownloader.enqueue(task)) {
        _desktopSlots.release(rec.id);
        if (await _tryNext(rec) || _isCanceled(rec.id)) return;
        _put(
          _liveGeneration(rec).copyWith(
            status: DownloadStatus.failed,
            error: () => "Couldn't start download",
          ),
        );
        notifyListeners();
      }
    } else {
      _mp4Queue.add(task);
    }
  }

  /// Share server cooldowns across Windows probes, HLS and subtitle requests.
  Future<void> _rememberDownloadHostCooldown(
    Uri uri,
    String? retryAfter,
  ) async {
    try {
      await _downloadPrefs.rememberHostCooldown(
        uri,
        retryAfter,
        now: _retryScheduler.now(),
      );
    } catch (_) {
      // Storage failures must not hide429 or strand active transfer capacity.
      AppLogger.instance.log(
        '[download] Could not save host cooldown',
        level: 'E',
      );
    }
  }

  /// Windows HLS requests share persisted host limits with direct-file jobs.
  /// [resilient] is for the episode video itself: it waits out network drops
  /// and carries on from the saved segment (see [HlsDownloader.resilient]).
  HlsDownloader _desktopHlsDownloader({
    HlsAudioMux? muxAudio,
    bool resilient = false,
  }) => HlsDownloader(
    _dio,
    muxAudio: muxAudio,
    isHostCoolingDown: (uri) =>
        _downloadPrefs.hostCooldownUntil(uri, now: _retryScheduler.now()) !=
        null,
    onRateLimited: _rememberDownloadHostCooldown,
    resilient: resilient,
    waitForNetwork: resilient ? () => waitForNetwork() : null,
    retryDelays: resilient ? hlsRetryDelays : null,
    networkPatience: hlsNetworkPatience,
  );

  // ── Weak network (Windows) ────────────────────────────────────────────────

  /// True while the app knows the network is down. Tests replace it.
  @visibleForTesting
  bool Function() networkOffline = () =>
      BootConnectivity.instance.offline.value;

  /// Completes when the network is up again (at once when it already is).
  /// Tests replace it.
  @visibleForTesting
  Future<void> Function() waitForNetwork = _waitUntilOnline;

  /// Waits between tries of one failed HLS request; null keeps the
  /// downloader's own (1, 2, 4, 8, then 15 s). Tests make them short.
  @visibleForTesting
  List<Duration>? hlsRetryDelays;

  /// How long one HLS request may keep failing while the network looks up
  /// before the run stops and the row waits (see [networkRetryDelay]).
  @visibleForTesting
  Duration hlsNetworkPatience = const Duration(minutes: 3);

  /// How long a row waits before trying again after the network failed it.
  /// The reconnect hook wakes it sooner when the network comes back.
  @visibleForTesting
  Duration networkRetryDelay = const Duration(seconds: 15);

  /// Network give-ups in a row with no new segment saved. After this many
  /// while the network looks up, the host itself is treated as down and the
  /// normal next-mirror path runs, so a dead host cannot wait forever.
  static const int _networkStrikeLimit = 5;
  final Map<String, int> _networkStrikes = {};

  /// Fresh stream links fetched after a 403/410 in a row; capped so an
  /// always-refusing host cannot loop.
  static const int _linkRefreshLimit = 3;
  final Map<String, int> _linkRefreshes = {};

  static Future<void> _waitUntilOnline() {
    final net = BootConnectivity.instance;
    // A request just failed: check now instead of at the next timer tick.
    net.suspectOffline();
    if (!net.offline.value) return Future.value();
    final back = Completer<void>();
    void check() {
      if (net.offline.value || back.isCompleted) return;
      net.offline.removeListener(check);
      back.complete();
    }

    net.offline.addListener(check);
    return back.future;
  }

  /// Puts [snapshot] back in line to try again after [delay], keeping its
  /// storage key and file so the next run carries on where this one stopped.
  /// Holds no transfer slot while it waits. Returns false when the row is no
  /// longer this job's (canceled, replaced) or the user paused it.
  Future<bool> _queueNetworkWait(
    DownloadRecord snapshot, {
    Duration? delay,
    String message = 'Waiting for the network to come back',
  }) async {
    if (!_ownsDownloadGeneration(snapshot)) return false;
    final current = _records[snapshot.id]!;
    if (current.status == DownloadStatus.paused) return false;
    final wait =
        delay ??
        (networkOffline() ? const Duration(seconds: 60) : networkRetryDelay);
    final waiting = current.copyWith(
      status: DownloadStatus.queued,
      retryAt: () => _retryScheduler.now().add(wait).millisecondsSinceEpoch,
      retryHost: () => null,
      autoResumePending: true,
      error: () => message,
    );
    _tasks.remove(waiting.id);
    _records[waiting.id] = waiting;
    try {
      await _box.put(waiting.id, waiting.toMap());
    } catch (_) {
      // Not saved: the timer below still brings it back while the app runs.
    }
    if (!_ownsDownloadGeneration(waiting) ||
        _records[waiting.id]?.status != DownloadStatus.queued) {
      return false;
    }
    _armPendingRetry(_records[waiting.id]!);
    if (!_disposed) notifyListeners();
    return true;
  }

  /// Reconnect hook: every row waiting for the network tries again now
  /// instead of waiting out its timer. Rows waiting on a host's rate limit
  /// (they name a host) keep their wait.
  @visibleForTesting
  Future<void> wakeNetworkWaiters() async {
    if (_disposed || !Platform.isWindows) return;
    final now = _retryScheduler.now().millisecondsSinceEpoch;
    for (final rec in _records.values.toList()) {
      if (rec.isTorrent ||
          rec.status != DownloadStatus.queued ||
          !rec.autoResumePending ||
          rec.retryAt == null ||
          rec.retryHost != null ||
          rec.retryAt! <= now) {
        continue;
      }
      final ready = rec.copyWith(retryAt: () => now);
      _records[rec.id] = ready;
      _armPendingRetry(ready);
    }
  }

  /// One log line per stopped Windows HLS run: the reason code and how far
  /// it got, never a link.
  void _logHlsStop(DownloadRecord rec, HlsDownloader? hls, String failure) {
    final reason = failure.length > 120 ? failure.substring(0, 120) : failure;
    final episode = rec.episodeNumber?.toInt();
    final at = hls == null
        ? ''
        : ' seg ${hls.segmentsWritten}/${hls.segmentsTotal}'
              '${hls.resumedFrom > 0 ? ' (resumed at ${hls.resumedFrom})' : ''}';
    AppLogger.instance.log(
      '[download] HLS $reason — ${rec.showTitle} · '
      '${episode == null ? rec.episodeTitle : 'E$episode'}$at',
      level: failure == HlsDownloader.networkResult ? 'W' : 'E',
    );
  }

  /// Windows HLS outcomes that should try again later on the same file
  /// rather than move to another mirror. Returns true when handled.
  Future<bool> _retryHlsLater(
    DownloadRecord rec,
    HlsDownloader hls,
    String failure,
    TransferLease? lease,
  ) async {
    switch (failure) {
      case HlsDownloader.networkResult:
        final strikes = hls.segmentsWritten > hls.resumedFrom
            ? 1
            : (_networkStrikes[rec.id] ?? 0) + 1;
        _networkStrikes[rec.id] = strikes;
        if (strikes > _networkStrikeLimit && !networkOffline()) return false;
        lease?.release();
        await _queueNetworkWait(rec);
        return true;
      case HlsDownloader.expiredResult:
        // Counted only while no new segment is saved between refreshes: on
        // a slow line, links that expire every so often must not end a
        // download that keeps moving.
        final refreshes = hls.segmentsWritten > hls.resumedFrom
            ? 1
            : (_linkRefreshes[rec.id] ?? 0) + 1;
        _linkRefreshes[rec.id] = refreshes;
        if (refreshes > _linkRefreshLimit) return false;
        lease?.release();
        // Fetch the stream link again now; the saved segments are kept.
        await _queueNetworkWait(
          rec,
          delay: Duration.zero,
          message: 'Refreshing the stream link',
        );
        return true;
      case HlsDownloader.busyResult:
        lease?.release();
        await _queueNetworkWait(
          rec,
          delay: const Duration(seconds: 5),
          message: 'Waiting for the earlier attempt to stop',
        );
        return true;
      case HlsDownloader.finishLaterResult:
        // Every segment is saved; only the final rename failed. Nothing is
        // lost by waiting, and the next run only renames the file.
        lease?.release();
        await _queueNetworkWait(
          rec,
          delay: const Duration(seconds: 30),
          message: 'Waiting to save the finished file (is it open somewhere?)',
        );
        return true;
    }
    return false;
  }

  /// Where the Windows HLS download of [rec] is saved.
  String _windowsHlsOutput(DownloadRecord rec) =>
      '${_windowsVideoDirectory(rec)}/${_mediaFileStem(rec)}.ts';

  /// [_windowsHlsOutput], or null when the folder cannot be worked out (no
  /// download folder chosen yet).
  String? _windowsHlsOutputOrNull(DownloadRecord rec) {
    try {
      return _windowsHlsOutput(rec);
    } catch (_) {
      return null;
    }
  }

  /// The server and quality of [source], saved with HLS progress so a later
  /// run can find the same server again. No link in it.
  static String _hlsSourceTag(VideoSource source) =>
      '${downloadServerName(source)}|${source.quality ?? ''}'.toLowerCase();

  /// True when [rec] still owns a finished file at [path] (its saved file, or
  /// an older copy it keeps until a replacement is done).
  static bool _keepsMediaPath(DownloadRecord rec, String path) {
    String norm(String value) =>
        p.normalize(value).replaceAll('/', r'\').toLowerCase();
    final target = norm(path);
    return [
      rec.filePath,
      rec.supersededPath,
      ...rec.retainedMediaPaths,
    ].any((kept) => kept != null && norm(kept) == target);
  }

  /// Windows: moves the server the saved HLS progress of [rec] came from to
  /// the front of [ranked]. Leaves the order alone when there is no saved
  /// progress or that server is not offered this time.
  Future<List<VideoSource>> _preferSavedHlsSource(
    DownloadRecord rec,
    List<VideoSource> ranked,
  ) async {
    if (rec.isTorrent || ranked.length < 2) return ranked;
    final output = _windowsHlsOutputOrNull(rec);
    if (output == null) return ranked;
    final tag = await HlsDownloader.readSourceTag(output);
    if (tag == null) return ranked;
    final at = ranked.indexWhere((s) => _hlsSourceTag(s) == tag);
    if (at <= 0) return ranked;
    return [ranked[at], ...ranked.take(at), ...ranked.skip(at + 1)];
  }

  /// Windows: removes the resumable leftovers of an HLS download once its
  /// running attempt (if any) has stopped. Used by cancel and delete.
  Future<void> _discardHlsPartial(DownloadRecord rec) async {
    if (!Platform.isWindows || rec.isTorrent) return;
    try {
      final output = _windowsHlsOutput(rec);
      final running = _foregroundHlsAttempts[rec.id];
      if (running != null && running.storageKey == rec.storageKey) {
        await running.done.catchError((Object _) {});
      }
      await HlsDownloader.discardPartial(output);
    } catch (_) {
      // Best effort: a leftover partial is never shown as an episode.
    }
  }

  /// Windows: true when a direct-file download of [rec] left a partial and its
  /// validators on disk, so a new attempt carries on with a Range request
  /// instead of starting at 0 (see [DesktopDirectResume]).
  Future<bool> _hasDirectPartial(DownloadRecord rec) async {
    if (!Platform.isWindows || rec.isTorrent || rec.filePath != null) {
      return false;
    }
    try {
      final directory = _windowsVideoDirectory(rec);
      final stem = _mediaFileStem(rec);
      if (await DesktopDirectResume.hasProgress(directory, stem)) return true;
      // A DASH save keeps its finished video or audio part the same way.
      if (await DesktopDashDownloader.hasProgress(
        p.join(directory, '$stem.mp4'),
      )) {
        return true;
      }
    } catch (_) {
      // No download folder chosen yet; chunk partials may still exist.
    }
    // A multi-connection download keeps its partials per chunk in the temp
    // folder instead of `<video>.dlpart`.
    try {
      return await DesktopDirectResume.hasChunkProgress(
        (await getTemporaryDirectory()).path,
        rec.id,
      );
    } catch (_) {
      return false;
    }
  }

  /// Windows: removes the resumable leftovers of a direct-file download of
  /// [rec] (its `.dlpart` files and any chunk partials). Used by cancel,
  /// delete and a Retry that starts a new file name.
  ///
  /// Chunk partials are named by the record id, which a new attempt keeps,
  /// so the clean-up is remembered in [_directDiscards] and a new attempt
  /// waits for it (see [_awaitDirectDiscard]) instead of racing it.
  Future<void> _discardDirectPartial(DownloadRecord rec) {
    if (!Platform.isWindows || rec.isTorrent) return Future<void>.value();
    final previous = _directDiscards[rec.id];
    late final Future<void> run;
    run = () async {
      if (previous != null) await previous;
      await _discardDirectPartialNow(rec);
    }().whenComplete(() {
      if (identical(_directDiscards[rec.id], run)) {
        _directDiscards.remove(rec.id);
      }
    });
    _directDiscards[rec.id] = run;
    return run;
  }

  /// Windows: the direct-file clean-ups still running, by record id.
  final Map<String, Future<void>> _directDiscards = {};

  /// Windows: waits until no clean-up of [id]'s direct-file leftovers is
  /// running, so a new attempt's chunk files are never removed by an older
  /// cancel, delete or Retry.
  Future<void> _awaitDirectDiscard(String id) async {
    while (true) {
      final pending = _directDiscards[id];
      if (pending == null) return;
      await pending.catchError((Object _) {});
    }
  }

  /// Does the work of [_discardDirectPartial].
  Future<void> _discardDirectPartialNow(DownloadRecord rec) async {
    try {
      String? temp;
      try {
        temp = (await getTemporaryDirectory()).path;
      } catch (_) {
        temp = null;
      }
      // A DASH save's finished video/audio parts and their note.
      await DesktopDashDownloader.discardLeftovers(
        p.join(_windowsVideoDirectory(rec), '${_mediaFileStem(rec)}.mp4'),
      );
      await DesktopDirectResume.discard(
        _windowsVideoDirectory(rec),
        _mediaFileStem(rec),
        taskId: rec.id,
        tempDirectory: temp,
      );
    } catch (_) {
      // Best effort: a leftover partial is never shown as an episode.
    }
  }

  /// Windows: removes the chunk partials of a finished download of [id].
  Future<void> _discardDirectChunks(String id) async {
    if (!Platform.isWindows) return;
    try {
      await DesktopDirectResume.discardChunks(
        (await getTemporaryDirectory()).path,
        id,
      );
    } catch (_) {}
  }

  /// Hand an HLS source to the foreground-service isolate so it downloads in
  /// true background. We resolve the path here (UI isolate owns path_provider),
  /// start the service, and dispatch the job; progress/done/failed come back via
  /// [_listenBackgroundService].
  Future<void> _startHlsDownload(
    DownloadRecord rec,
    VideoSource source, {
    TransferLease? lease,
  }) async {
    if (Platform.isWindows && !_ownsDownloadGeneration(rec)) {
      lease?.release();
      return;
    }
    // Windows keeps the row's progress: the download carries on from its
    // saved segment and reports the real figure as soon as it starts.
    _put(
      rec.copyWith(
        status: DownloadStatus.downloading,
        progress: Platform.isWindows ? rec.progress : 0,
      ),
    );
    notifyListeners();
    HlsDownloadJournal? journal;
    HlsDownloader? desktopHls;
    String? audioFailure;
    try {
      final docs = Platform.isWindows
          ? await getApplicationSupportDirectory()
          : await getApplicationDocumentsDirectory();
      final safeShow = _safe(rec.showTitle);
      final dir = Directory('${docs.path}/$_sharedDir/$safeShow');
      await dir.create(recursive: true);
      // Download the concatenated TS to a local temp with an honest .ts name;
      // the main isolate finalizes it (remux → real .mp4 on Android, else keep
      // the .ts) once the service reports done — see _finalizeHls.
      final outputPath = '${dir.path}/${_mediaFileStem(rec)}.ts';

      if (Platform.isWindows) {
        final folder = Directory(_windowsVideoDirectory(rec));
        await folder.create(recursive: true);
        final destination = '${folder.path}/${outputPath.split('/').last}';
        if (!_ownsDownloadGeneration(rec)) return;
        var lastProgressUpdate = 0;
        // The last figure the downloader reported, even one the throttle
        // below skipped, so a stopped run shows how far it really got.
        var latestProgress = rec.progress;
        final audioMux = DesktopAudioMux();
        desktopHls = _desktopHlsDownloader(
          muxAudio: audioMux.available ? audioMux.merge : null,
          resilient: true,
        );
        final failure = await desktopHls.download(
          url: source.url,
          headers: source.headers ?? {},
          outputPath: destination,
          preferredQuality: rec.quality,
          connections: _downloadPrefs.connectionsPerDownload,
          preferredAudioLanguage: rec.serverPreference?.audioLanguage,
          // Cancel, delete or a new Retry generation throws the partial
          // away. A user pause (dl-5 Pause all / dl-6) or the app closing
          // only stops it: the partial and its saved position stay, and the
          // next run carries on from there.
          canceled: () => !_disposed && !_ownsDownloadGeneration(rec),
          paused: () => _disposed || _pausedByUser(rec.id),
          resumeKey: '${rec.id}|${rec.storageKey}',
          sourceTag: _hlsSourceTag(source),
          // The older app wrote straight into the final name, so a file
          // already there that no record keeps is a half episode: it goes
          // once this run has its first bytes, and never looks finished.
          discardStaleOutput: !_keepsMediaPath(rec, destination),
          onProgress: (progress) {
            if (!_ownsDownloadGeneration(rec)) return;
            // A late tick must not flip a paused row back to downloading.
            if (_pausedByUser(rec.id)) return;
            latestProgress = progress;
            final now = DateTime.now().millisecondsSinceEpoch;
            if (progress < 1 && now - lastProgressUpdate < 250) return;
            lastProgressUpdate = now;
            // Keep the latest known size; speed is estimated (dl-5/7).
            _putProgress(
              (_records[rec.id] ?? rec).copyWith(
                status: DownloadStatus.downloading,
                progress: progress,
              ),
            );
          },
        );
        if (!_ownsDownloadGeneration(rec)) return;
        if (failure != null) {
          final latest = _records[rec.id];
          if (latest != null && latest.progress != latestProgress) {
            _records[rec.id] = latest.copyWith(progress: latestProgress);
          }
        }
        // Paused mid-stream: leave the record paused; the lease is released
        // by the caller. Resume re-resolves the stream and carries on from
        // the saved segment.
        if (failure != null && _pausedByUser(rec.id)) return;
        if (failure != null) {
          _logHlsStop(rec, desktopHls, failure);
          // A network drop, an expired link or a still-closing earlier run:
          // wait and carry on with the same file, no next mirror.
          if (await _retryHlsLater(rec, desktopHls, failure, lease)) return;
          // Preserve only fixed audio diagnostics. Transport exceptions may
          // contain signed URLs, so unexpected failures retain generic text.
          const safeAudioErrors = {
            'This stream requires the bundled audio merge engine',
            'The bundled audio merge engine is unavailable',
            'Audio merge timed out',
            'The selected audio could not be merged with this video',
            'The audio merge engine could not finish',
            'The selected audio could not be saved',
          };
          if (safeAudioErrors.contains(failure) ||
              RegExp(
                r'^The selected audio language \([a-z]{2,3}\) is unavailable in this stream$',
              ).hasMatch(failure)) {
            audioFailure = failure;
          }
          throw StateError(failure);
        }
        _networkStrikes.remove(rec.id);
        _linkRefreshes.remove(rec.id);
        await _markDone(rec, destination);
        notifyListeners();
        return;
      }

      // Background HLS isolate needs flutter_background_service (Android/iOS only).
      if (isAppleTv) {
        throw UnsupportedError(
          'Background HLS downloads are not available on Apple TV',
        );
      }

      final job = <String, dynamic>{
        'id': rec.id,
        'url': source.url,
        'headers': source.headers ?? const <String, String>{},
        'outputPath': outputPath,
        'quality': rec.quality,
        'label': 'E${rec.episodeNumber?.toInt() ?? ''}',
        'showTitle': rec.showTitle,
        'sharedSubDir': '$_sharedDir/$safeShow',
        // Custom SAF folder (if any): the isolate can't SAF-write, so it hands
        // the local temp back and the main isolate moves it into this tree.
        'customUri': _downloadPrefs.locationUri,
        // How many episodes run at once + segment connections per download.
        'parallel': _downloadPrefs.parallelDownloads,
        'connections': _downloadPrefs.connectionsPerDownload,
      };
      journal = await DownloadService.jobJournal();
      await journal.save(job);
      if (_isCanceled(rec.id)) {
        await journal.remove(rec.id);
        return;
      }

      final service = DownloadService.instance;
      if (!await service.isRunning()) await service.startService();
      service.invoke('download', job);
    } catch (_) {
      await journal?.remove(rec.id);
      if (_isCanceled(rec.id) ||
          (Platform.isWindows && !_ownsDownloadGeneration(rec))) {
        lease?.release();
        return;
      }
      // A user pause that surfaced as an error keeps the row paused.
      if (Platform.isWindows && _pausedByUser(rec.id)) {
        lease?.release();
        return;
      }
      final rateLimited = desktopHls?.rateLimited == true;
      if (rateLimited) {
        await _queueHostRetry(
          rec,
          desktopHls?.rateLimitedUri ?? Uri.parse(source.url),
          received429: desktopHls?.receivedRateLimitResponse == true,
        );
        lease?.release();
        return;
      }
      if (!rateLimited) {
        lease?.release();
        if (await _tryNext(rec)) return;
      }
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () => rateLimited
              ? downloadFailureMessage(null, statusCode: 429)
              : audioFailure ?? "Couldn't start download",
        ),
      );
      notifyListeners();
      // A rate-limited predecessor must publish its final state before FIFO
      // admits another episode; the persistent host deadline is already saved.
      lease?.release();
    }
  }

  /// Windows: saves a DASH [source] as one MP4 at the record's picked
  /// height (nearest lower when this episode lacks it) plus matching audio.
  /// Mirrors the Windows half of [_startHlsDownload]: progress, pause,
  /// cancel, next-mirror fallback and the same finished-file bookkeeping.
  Future<void> _startDashDownload(
    DownloadRecord rec,
    VideoSource source, {
    TransferLease? lease,
  }) async {
    if (!_ownsDownloadGeneration(rec)) {
      lease?.release();
      return;
    }
    _put(rec.copyWith(status: DownloadStatus.downloading, progress: 0));
    notifyListeners();
    String? failure;
    try {
      final folder = Directory(_windowsVideoDirectory(rec));
      await folder.create(recursive: true);
      final destination = p.join(folder.path, '${_mediaFileStem(rec)}.mp4');
      // An older cancel or Retry may still be removing this name's saved
      // parts; start only once it is done, so it cannot remove this run's.
      await _awaitDirectDiscard(rec.id);
      if (!_ownsDownloadGeneration(rec)) return;
      var lastProgressUpdate = 0;
      failure = await _dashDownloader.download(
        url: source.url,
        headers: source.headers ?? const {},
        outputPath: destination,
        quality: rec.quality,
        audioLanguage: rec.serverPreference?.audioLanguage,
        // Pause stops the engine like a cancel; Resume reuses a finished
        // video or audio part (DesktopDashDownloader keeps them).
        canceled: () => !_ownsDownloadGeneration(rec) || _pausedByUser(rec.id),
        onProgress: (progress) {
          if (!_ownsDownloadGeneration(rec) || _pausedByUser(rec.id)) return;
          // At most four row updates a second, like the HLS path.
          final now = DateTime.now().millisecondsSinceEpoch;
          if (progress < 1 && now - lastProgressUpdate < 250) return;
          lastProgressUpdate = now;
          _putProgress(
            (_records[rec.id] ?? rec).copyWith(
              status: DownloadStatus.downloading,
              progress: progress,
            ),
          );
        },
      );
      if (!_ownsDownloadGeneration(rec)) return;
      // Paused mid-transfer: the row stays paused; the caller frees the slot.
      if (failure != null && _pausedByUser(rec.id)) return;
      if (failure == null) {
        // Chunks an earlier direct-file mirror of this episode left.
        unawaited(_discardDirectChunks(rec.id));
        await _markDone(rec, destination);
        notifyListeners();
        return;
      }
    } catch (_) {
      failure = 'The download engine could not finish';
    }
    if (!_ownsDownloadGeneration(rec) || _pausedByUser(rec.id)) {
      lease?.release();
      return;
    }
    AppLogger.instance.log(
      '[download] DASH save failed (${rec.showTitle} · ${rec.episodeTitle}): '
      '$failure',
      level: 'E',
    );
    // The slot must be free before the next mirror asks for one.
    lease?.release();
    if (await _tryNext(rec)) return;
    final reason = failure;
    _put(rec.copyWith(status: DownloadStatus.failed, error: () => reason));
    notifyListeners();
  }

  /// Storage volumes downloads can target without the SAF picker. That list
  /// came from an Android-only native channel, so on Windows it is always
  /// empty (kept because the downloads screens and test fakes reference it).
  Future<List<({String path, String label, bool removable})>>
  listDownloadVolumes() async => const [];

  /// Finalizes an HLS download the isolate left as a local `.ts` temp: on Android
  /// remux it into a real, seekable `.mp4` (falling back to the `.ts` if the
  /// remux can't handle the stream); iOS keeps the `.ts` (no MediaMuxer, and mpv
  /// plays a correctly-named `.ts` fine — the frame-skipping was purely the old
  /// `.mp4` mislabel). Then move the result into the custom SAF folder or public
  /// Downloads. Returns the final stored path (or the local one on move failure).
  Future<String?> _finalizeHls(
    String tsPath, {
    String? customUri,
    String? subDir,
  }) async {
    final dir = subDir ?? _sharedDir;
    // A detected drive is a plain volume path (not a content:// SAF tree) — an
    // app-specific external dir we can write to with plain File I/O. Remux the
    // .ts into a real .mp4 STRAIGHT onto the volume, avoiding a big post-move.
    final dest = videoDestination(
      // keepPrivate is read live from the singleton; `customUri` stays the
      // enqueue-time snapshot it has always been, so a mid-flight folder
      // change behaves exactly as before.
      keepPrivate: _downloadPrefs.keepPrivate,
      locationUri: customUri,
    );
    final isVolume = dest == VideoDestination.detectedVolume;
    if (isVolume) {
      // iOS (no MediaMuxer): just move the .ts onto the chosen location.
      return await _moveToVolume(tsPath, customUri!, dir) ?? tsPath;
    }

    // ── Picked SAF folder / default public Downloads (unchanged) ──
    // The Android-only MediaMuxer remux to .mp4 was removed: Windows keeps the
    // honestly-labelled .ts.
    final publish = tsPath; // already an honest .ts
    if (dest == VideoDestination.safTree) {
      final moved = await _moveIntoTree(
        publish,
        customUri!,
        publish.split('/').last,
      );
      return moved ?? publish;
    }
    if (dest != VideoDestination.publicDownloads) {
      // privateStorage: the remuxed file is already in app-documents.
      return publish;
    }
    try {
      final moved = await _fileDownloader.moveFileToSharedStorage(
        publish,
        SharedStorage.downloads,
        directory: dir,
      );
      return moved ?? publish;
    } catch (_) {
      return publish;
    }
  }

  /// Move a finished local file onto a detected drive (a plain app-specific
  /// external volume path — USB/SSD/SD). Cross-filesystem, so copy+delete
  /// (rename fails across mounts). Returns the new path, or null on failure so
  /// the caller keeps the local copy.
  Future<String?> _moveToVolume(
    String localPath,
    String volumeBase,
    String subDir,
  ) async {
    try {
      final dir = Directory('$volumeBase/$subDir');
      await dir.create(recursive: true);
      final dest = '${dir.path}/${localPath.split('/').last}';
      await File(localPath).copy(dest);
      try {
        await File(localPath).delete();
      } catch (_) {}
      return dest;
    } catch (_) {
      return null;
    }
  }

  /// Save this download's subtitles beside it, from both places they come in:
  /// the sidecar files a [source] advertises, and — for HLS — the subtitle
  /// renditions named in the master playlist.
  ///
  /// The second is why a downloaded episode could come back with none. An HLS
  /// stream carries its subtitles as their own rendition, nothing read the
  /// master's `#EXT-X-MEDIA:TYPE=SUBTITLES` lines, and the remux to MP4 cannot
  /// carry a subtitle track anyway — MediaMuxer refuses the format and
  /// [TsRemuxer] logs it as unsupported. Pulled out as a sidecar they survive.
  ///
  /// Best-effort: stored in private app storage, idempotent (skips if already
  /// saved), and any failure just leaves the download without sidecar subs.
  /// Snapshot barrier for service ownership handover and deterministic shutdown
  /// checks. Subtitle work stays independent of the video transfer queue.
  @visibleForTesting
  Future<void> get subtitleWorkCompleted => Future.wait(_subtitleWork.toList());

  /// Snapshot barrier for foreground worker handover; no timers or new work.
  @visibleForTesting
  Future<void> get foregroundHlsWorkCompleted =>
      Future.wait(_foregroundHlsWork.toList());

  /// Retain background jobs until settled instead of losing their lifecycle.
  void _scheduleSubtitles(DownloadRecord rec, VideoSource source) {
    if (_disposed) return;
    final work = _fetchSubtitles(
      rec,
      source,
    ).then<void>((_) {}).catchError((Object _) {});
    _subtitleWork.add(work);
    unawaited(work.whenComplete(() => _subtitleWork.remove(work)));
  }

  // ── Subtitle backfill ─────────────────────────────────────────────────────
  // Finished downloads that ended up without subtitles get them later from
  // the source they were downloaded from, using what the record already keeps
  // (source, episode link, cut, server). Only subtitle files are fetched.

  /// Backfills in flight, by record id, so the player and the sweep share one.
  final Map<String, Future<SubtitleBackfillResult>> _subtitleBackfills = {};

  /// The background pass over all downloads (Windows); null until started.
  SubtitleBackfillSweep? _subtitleSweep;

  /// True once [_startSubtitleSweep] ran, so it only arms itself once.
  bool _subtitleSweepStarted = false;

  /// The delayed first pass of the sweep; cancelled by [dispose], so a
  /// manager that lives less than the delay (tests, a quick restart) never
  /// opens the ledger box or asks a source for anything.
  Timer? _subtitleSweepStart;

  /// The sweep being created (its box opening), shared by concurrent callers.
  Future<SubtitleBackfillSweep?>? _subtitleSweepCreating;

  /// The sweep's Hive box once opened; closed by [dispose] together with the
  /// sweep, so no file stays held after the manager is gone.
  Box<Map>? _subtitleLedgerBox;

  /// Downloads that finished before the sweep existed; handed to it when it
  /// is created, so they get the same delayed check as later finishes.
  final Set<String> _finishedBeforeSweep = {};

  /// Records already seen as finished, so each new finish is noted once.
  final Set<String> _seenFinished = {};

  /// Most time spent waiting for a CloudStream source's late subtitle links.
  static const Duration _lateSubtitleWait = Duration(seconds: 30);

  /// The download whose video is the file at [path], or null.
  DownloadRecord? recordForFile(String path) {
    if (path.isEmpty) return null;
    for (final rec in _records.values) {
      final file = rec.filePath;
      if (file != null && file.isNotEmpty && _sameMediaPath(file, path)) {
        return rec;
      }
    }
    return null;
  }

  /// Fetches the subtitles of the finished download [id] when it has no
  /// usable subtitle file (none, or only empty/header-only ones).
  ///
  /// The episode is resolved again on the same source it was downloaded from
  /// (the record's saved source, picked Z mode source and sub/dub cut; never
  /// another source), the link of the saved server is preferred, and only its
  /// subtitle tracks are downloaded, into the folder and with the names a
  /// download uses. The record and the folder metadata list them afterwards,
  /// so offline playback finds them. The video is never downloaded again.
  /// Calls for the same record while one runs share it.
  Future<SubtitleBackfillResult> backfillSubtitles(String id) {
    final running = _subtitleBackfills[id];
    if (running != null) return running;
    final work = _backfillSubtitles(id).catchError(
      (Object e) => SubtitleBackfillResult(
        SubtitleBackfillOutcome.failed,
        reason: e.runtimeType.toString(),
      ),
    );
    _subtitleBackfills[id] = work;
    unawaited(work.whenComplete(() => _subtitleBackfills.remove(id)));
    return work;
  }

  /// The work behind [backfillSubtitles].
  Future<SubtitleBackfillResult> _backfillSubtitles(String id) async {
    final rec = _records[id];
    if (_disposed || rec == null || !subtitleBackfillEligible(rec)) {
      return const SubtitleBackfillResult(
        SubtitleBackfillOutcome.skipped,
        reason: 'not a finished download with its source link',
      );
    }
    final existing = usableSubtitlesFor(rec);
    if (existing.isNotEmpty) {
      return SubtitleBackfillResult(
        SubtitleBackfillOutcome.alreadyHas,
        subtitles: existing,
      );
    }
    if (networkOffline()) {
      return const SubtitleBackfillResult(
        SubtitleBackfillOutcome.skipped,
        reason: 'offline',
      );
    }
    List<VideoSource> all;
    try {
      // The same resolve a retry of this download uses.
      all = Platform.isWindows
          ? await _sourcesForSavedCategory(rec)
          : await _repo.sources(rec.episodeUrl, sourceId: rec.sourceId);
    } catch (e) {
      return SubtitleBackfillResult(
        SubtitleBackfillOutcome.failed,
        reason: 'resolve failed (${e.runtimeType})',
      );
    }
    if (!_ownsDownloadGeneration(rec)) {
      return const SubtitleBackfillResult(SubtitleBackfillOutcome.skipped);
    }
    if (all.isEmpty) {
      return const SubtitleBackfillResult(
        SubtitleBackfillOutcome.failed,
        reason: 'the source returned no links',
      );
    }
    // Only links of the downloaded cut: a dub's tracks may not fit a sub.
    final sameCut = sourcesForDownloadCategory(all, rec.category);
    var pool = sameCut.isEmpty ? all : sameCut;
    var ranked = Platform.isWindows
        ? _rankedForRecord(rec, pool)
        : _ranked(pool, rec.quality, category: rec.category);
    if (ranked.isEmpty) ranked = pool;
    var offers = subtitleOffersFor(ranked.first, pool);
    // CloudStream hands subtitles over separately and may still be adding
    // links; read what it gathered before deciding there are none.
    if (offers.isEmpty && !ZmodeIds.isZ(rec.episodeUrl)) {
      final late = await _lateSubtitleLinks(rec);
      if (late.isNotEmpty) {
        pool = [...pool, ...sourcesForDownloadCategory(late, rec.category)];
        offers = subtitleOffersFor(ranked.first, pool);
      }
    }
    // Without advertised tracks, an HLS link may carry subtitle renditions.
    final hls = ranked.where(_isHls).firstOrNull;
    final source = offers.isNotEmpty || hls == null ? ranked.first : hls;
    final fetched = await _fetchSubtitles(
      rec,
      source,
      mirrors: pool,
      backfill: true,
    );
    if (fetched.saved.isNotEmpty) {
      return SubtitleBackfillResult(
        SubtitleBackfillOutcome.saved,
        subtitles: fetched.saved,
      );
    }
    final now = _records[id];
    if (now != null) {
      final usable = usableSubtitlesFor(now);
      if (usable.isNotEmpty) {
        return SubtitleBackfillResult(
          SubtitleBackfillOutcome.alreadyHas,
          subtitles: usable,
        );
      }
    }
    return fetched.offered == 0
        ? const SubtitleBackfillResult(SubtitleBackfillOutcome.noneOffered)
        : const SubtitleBackfillResult(
            SubtitleBackfillOutcome.failed,
            reason: 'every subtitle request failed',
          );
  }

  /// Links a CloudStream source added after the resolve returned (its
  /// subtitle callbacks can come late), read for at most [_lateSubtitleWait].
  /// Empty for other sources or on any failure.
  Future<List<VideoSource>> _lateSubtitleLinks(DownloadRecord rec) async {
    final deadline = DateTime.now().add(_lateSubtitleWait);
    var found = const <VideoSource>[];
    while (!_disposed && DateTime.now().isBefore(deadline)) {
      ({List<VideoSource> sources, bool done}) polled;
      try {
        polled = await _repo
            .polledSources(
              rec.episodeUrl,
              sourceId: rec.resolveSourceId ?? rec.sourceId,
            )
            .timeout(const Duration(seconds: 10));
      } catch (_) {
        break;
      }
      found = polled.sources;
      if (polled.done || found.any((s) => s.subtitles.isNotEmpty)) break;
      await Future<void>.delayed(const Duration(seconds: 3));
    }
    return found;
  }

  /// Windows: starts the background subtitle pass. It runs [delay] after
  /// start-up, each time the network returns, and for each download that
  /// finishes (see [SubtitleBackfillSweep.noteFinished]).
  ///
  /// Nothing touches disk or the network before [delay] has passed (or the
  /// network comes back): only the finish listener and the reconnect task are
  /// attached now, in memory, and a cancellable timer does the rest
  /// ([_createSubtitleSweep]). A manager disposed before that, as in every
  /// unit test, never opens the ledger box.
  Future<void> _startSubtitleSweep({
    Duration delay = const Duration(seconds: 45),
  }) async {
    if (_disposed || _subtitleSweepStarted) return;
    _subtitleSweepStarted = true;
    // Everything already finished is covered by the first pass itself.
    _seenFinished.addAll([
      for (final rec in _records.values)
        if (rec.status == DownloadStatus.done) rec.id,
    ]);
    addListener(_noteFinishedDownloads);
    BootConnectivity.instance.addReconnectTask(_runSubtitleSweep);
    _subtitleSweepStart = Timer(delay, () => unawaited(_runSubtitleSweep()));
  }

  /// Opens the ledger box and creates the sweep, once; later calls share the
  /// first. Hands it the downloads that finished meanwhile. Returns null (and
  /// closes the box again) when the manager was disposed meanwhile.
  Future<SubtitleBackfillSweep?> _ensureSubtitleSweep() {
    final existing = _subtitleSweep;
    if (existing != null) return Future.value(existing);
    return _subtitleSweepCreating ??= _createSubtitleSweep();
  }

  /// The work behind [_ensureSubtitleSweep].
  Future<SubtitleBackfillSweep?> _createSubtitleSweep() async {
    if (_disposed) return null;
    Box<Map>? box;
    try {
      box = await openBoxSafely<Map>(SubtitleBackfillLedger.boxName);
    } catch (_) {
      // Memory only: the waits are just forgotten at the next start.
    }
    if (_disposed) {
      // Disposed while the box was opening: do not keep its file held.
      if (box != null && box.isOpen) {
        unawaited(box.close().catchError((Object _) {}));
      }
      return null;
    }
    _subtitleLedgerBox = box;
    final sweep = _subtitleSweep = SubtitleBackfillSweep(
      records: () => _records.values.toList(),
      backfill: (rec) => backfillSubtitles(rec.id),
      ledger: SubtitleBackfillLedger(box: box),
      offline: () => networkOffline(),
      busy: () => activeCount > 0,
    );
    for (final id in _finishedBeforeSweep) {
      final rec = _records[id];
      if (rec != null && rec.status == DownloadStatus.done) {
        sweep.noteFinished(rec);
      }
    }
    _finishedBeforeSweep.clear();
    return sweep;
  }

  /// One pass of the background subtitle sweep: the delayed start and the
  /// reconnect task. The first call creates the sweep ([_ensureSubtitleSweep]).
  Future<void> _runSubtitleSweep() async {
    if (_disposed) return;
    final sweep = await _ensureSubtitleSweep();
    if (_disposed || sweep == null) return;
    await sweep.run();
  }

  /// Hands each download that just finished to the sweep, once. Before the
  /// sweep exists the ids are kept and handed over when it is created.
  void _noteFinishedDownloads() {
    if (_disposed) return;
    final sweep = _subtitleSweep;
    for (final rec in _records.values) {
      if (rec.status != DownloadStatus.done) continue;
      if (!_seenFinished.add(rec.id)) continue;
      if (sweep == null) {
        _finishedBeforeSweep.add(rec.id);
      } else {
        sweep.noteFinished(rec);
      }
    }
  }

  /// Stops the subtitle sweep for [dispose]: cancels its pending start and
  /// its timers, drops its listener and reconnect task, and closes its Hive
  /// box so no file stays held. A pass in flight sees the sweep disposed and
  /// stops before writing to the ledger again.
  void _stopSubtitleSweep() {
    _subtitleSweepStart?.cancel();
    _subtitleSweepStart = null;
    BootConnectivity.instance.removeReconnectTask(_runSubtitleSweep);
    removeListener(_noteFinishedDownloads);
    _subtitleSweep?.dispose();
    _finishedBeforeSweep.clear();
    final box = _subtitleLedgerBox;
    _subtitleLedgerBox = null;
    if (box != null && box.isOpen) {
      unawaited(box.close().catchError((Object _) {}));
    }
  }

  /// Stable IDs are reused on retry. Only the current media generation may
  /// publish HLS results or subtitles, including after awaited I/O or disposal.
  bool _ownsDownloadGeneration(DownloadRecord snapshot) {
    if (_disposed) return false;
    final current = _records[snapshot.id];
    return current != null &&
        current.status != DownloadStatus.canceled &&
        current.sourceId == snapshot.sourceId &&
        current.showId == snapshot.showId &&
        current.episodeId == snapshot.episodeId &&
        current.storageKey == snapshot.storageKey;
  }

  /// Saves the subtitle tracks of [source] (or of the other links of the
  /// episode) next to the download [rec], and lists them in its record and
  /// folder metadata.
  ///
  /// Runs for every new download ([_scheduleSubtitles]) and for a finished
  /// download that has none ([backfill], see [backfillSubtitles]); [mirrors]
  /// are the other links of the episode, whose tracks are used when [source]
  /// carries none. Windows saves tracks whatever the viewer's subtitle
  /// setting is (even `off` or a dub): English plus the preferred language,
  /// or every track when only a few are offered
  /// ([downloadSubtitleSaveSelection]). Playback still starts with the
  /// viewer's choice. Files holding no cue are never kept on Windows.
  ///
  /// A backfill writes into `<video folder>/Subtitles` named after the video
  /// file itself (`<video name>_<language>_<n>.<ext>`), the layout the
  /// offline player and the folder metadata already read, and never
  /// overwrites a subtitle file that holds cues.
  ///
  /// Returns how many tracks were offered and the ones saved.
  Future<({int offered, List<OfflineSubtitle> saved})> _fetchSubtitles(
    DownloadRecord rec,
    VideoSource source, {
    List<VideoSource>? mirrors,
    bool backfill = false,
  }) async {
    const nothing = (offered: 0, saved: <OfflineSubtitle>[]);
    if (!_ownsDownloadGeneration(rec)) return nothing;
    final configured = GetIt.I.isRegistered<PlaybackPrefs>()
        ? GetIt.I<PlaybackPrefs>().subtitlePreference
        : '';
    final language = configured.isEmpty
        ? PlatformDispatcher.instance.locale.languageCode
        : configured;
    // Saving no longer depends on the preference: `off` (or a dub) still
    // saves the tracks, so the episode can be watched with subtitles offline
    // later. Phone and TV keep upstream's "every advertised track".
    final fromHls = _isHls(source);
    final offered = backfill
        ? subtitleOffersFor(source, mirrors ?? const [])
        : Platform.isWindows
        ? _windowsSubtitleOffers(rec, source)
        : source.subtitles;
    if (offered.isEmpty && !fromHls) return nothing;
    final live = _records[rec.id];
    if (live == null || live.status == DownloadStatus.canceled) return nothing;
    // Already saved (e.g. a retry mirror). A backfill only stops when those
    // files really show something; empty or header-only files are replaced.
    if (backfill
        ? usableSubtitlesFor(live).isNotEmpty
        : live.subtitles.isNotEmpty) {
      return (offered: offered.length, saved: <OfflineSubtitle>[]);
    }
    final saved = <OfflineSubtitle>[];
    // Windows backfill: beside the actual video, named after it.
    final besideVideo =
        backfill &&
        Platform.isWindows &&
        (live.filePath?.isNotEmpty ?? false);
    try {
      final docs = Platform.isWindows
          ? await getApplicationSupportDirectory()
          : await getApplicationDocumentsDirectory();
      if (!_ownsDownloadGeneration(rec)) return nothing;
      final safeShow = _safe(rec.showTitle);
      final dir = besideVideo
          ? Directory(p.join(p.dirname(live.filePath!), 'Subtitles'))
          : Platform.isWindows
          ? Directory('${_windowsVideoDirectory(rec)}/Subtitles')
          : Directory('${docs.path}/$_sharedDir/$safeShow/subs');
      await dir.create(recursive: true);
      if (!_ownsDownloadGeneration(rec)) return nothing;
      final subtitleStem = besideVideo
          ? p.basenameWithoutExtension(live.filePath!)
          : Platform.isWindows
          ? _mediaFileStem(rec)
          : '${safeShow}_E${rec.episodeNumber?.toInt() ?? ''}';
      var idx = 0;
      // A backfill keeps every subtitle file that already shows something:
      // it moves on to the next free number instead of overwriting it.
      String freePath(String Function(int index) name) {
        var path = name(idx);
        while (backfill && subtitleFileHasCues(path)) {
          idx++;
          path = name(idx);
        }
        return path;
      }

      final wanted = Platform.isWindows
          ? downloadSubtitleSaveSelection(
              offered,
              language,
              language: (sub) => sub.lang,
              label: (sub) => sub.label ?? '',
            )
          : offered;
      if (Platform.isWindows) {
        AppLogger.instance.log(
          '[download] subtitles for ${rec.showTitle} · ${rec.episodeTitle}: '
          '${wanted.length} of ${offered.length} offered track(s) '
          '(preference "$language"${backfill ? ', backfill' : ''})',
        );
      }
      for (final sub in wanted) {
        if (!_ownsDownloadGeneration(rec)) return nothing;
        if (Platform.isWindows) {
          final uri = Uri.tryParse(sub.url);
          if (uri == null ||
              _downloadPrefs.hostCooldownUntil(
                    uri,
                    now: _retryScheduler.now(),
                  ) !=
                  null) {
            continue;
          }
        }
        idx++;
        try {
          final ext = _subExt(sub.url, sub.format);
          final path = freePath(
            (n) => '${dir.path}/${subtitleStem}_${_safe(sub.lang)}_$n$ext',
          );
          final resp = await _dio.get<List<int>>(
            sub.url,
            options: Options(
              responseType: ResponseType.bytes,
              headers: source.headers,
            ),
          );
          // Disposal or a fresh same-ID attempt retires this response.
          if (!_ownsDownloadGeneration(rec)) return nothing;
          if (Platform.isWindows && resp.statusCode == 429) {
            await _rememberDownloadHostCooldown(
              resp.realUri,
              resp.headers.value('retry-after'),
            );
            continue;
          }
          // A custom provider validator may accept error status codes; those
          // bodies are never a completed Windows subtitle file.
          if (Platform.isWindows &&
              resp.statusCode != 200 &&
              resp.statusCode != 206) {
            continue;
          }
          final bytes = resp.data;
          if (bytes == null || bytes.isEmpty) continue;
          // Windows: a header-only file or an error page shows nothing and
          // would hide the episode from a later backfill.
          if (Platform.isWindows &&
              !subtitleTextHasCues(
                String.fromCharCodes(bytes).replaceAll('\u0000', ''),
                ext,
              )) {
            continue;
          }
          await File(path).writeAsBytes(bytes, flush: true);
          saved.add(
            OfflineSubtitle(
              lang: sub.lang,
              label: sub.label,
              path: path,
              isDefault: sub.isDefault,
            ),
          );
        } on DioException catch (error) {
          final response = error.response;
          if (Platform.isWindows && response?.statusCode == 429) {
            await _rememberDownloadHostCooldown(
              response!.realUri,
              response.headers.value('retry-after'),
            );
          }
          // Subtitles remain optional; a separate video host is unaffected.
        } catch (_) {
          /* skip this track */
        }
      }
      // HLS renditions, merged into one .vtt each. After the sidecars so an
      // explicitly advertised track wins when a stream offers both.
      // Windows only asks the stream when no advertised track was saved;
      // phone and TV keep upstream's "both, deduplicated".
      if (fromHls && (!Platform.isWindows || saved.isEmpty)) {
        final seen = saved.map((s) => '${s.lang}|${s.label}').toSet();
        final subtitleDownloader = Platform.isWindows
            ? _desktopHlsDownloader()
            : HlsDownloader(_dio);
        final tracks = await subtitleDownloader.fetchSubtitleTracks(
          source.url,
          source.headers ?? const {},
          preferredLanguage: Platform.isWindows ? language : null,
          alwaysSave: Platform.isWindows,
          canceled: () => !_ownsDownloadGeneration(rec),
        );
        for (final t in tracks) {
          if (!_ownsDownloadGeneration(rec)) return nothing;
          if (!seen.add('${t.lang}|${t.label}')) continue;
          // Windows: segments that carried no cue merge into an empty track.
          if (Platform.isWindows && !subtitleTextHasCues(t.vtt, '.vtt')) {
            continue;
          }
          idx++;
          try {
            final path = freePath((n) => '${dir.path}/${subtitleStem}_$n.vtt');
            await File(path).writeAsString(t.vtt, flush: true);
            saved.add(
              OfflineSubtitle(
                lang: t.lang,
                label: t.label,
                path: path,
                isDefault: t.isDefault,
              ),
            );
          } catch (_) {
            /* skip this track */
          }
        }
      }
      if (saved.isEmpty) return (offered: offered.length, saved: saved);
      // Re-read: the download may have been canceled/deleted while we fetched.
      final cur = _records[rec.id];
      // Canceled or deleted while fetching: `finally` deletes the files just
      // written, as upstream did, so no orphan sidecars are left behind.
      if (!_ownsDownloadGeneration(rec) || cur == null) return nothing;
      // A backfill replaces the old list: its files are missing or empty.
      final updated = cur.copyWith(subtitles: saved);
      _put(updated);
      notifyListeners();
      if (updated.status == DownloadStatus.done) {
        await _publishExternalSubtitles(updated);
        // Subtitles can finish after the video: refresh the manifest entry.
        _syncFolder(updated);
      }
      return (offered: offered.length, saved: saved);
    } catch (_) {
      /* no subtitles offline — non-fatal */
    } finally {
      // A disk write can finish after cancellation. Clean only this retired
      // attempt's unreferenced sidecars, never another manager's library.
      // Every platform: a download canceled or deleted mid-fetch otherwise
      // leaves orphan .vtt files (upstream deleted them on all platforms).
      if (!_disposed && !_ownsDownloadGeneration(rec)) {
        for (final subtitle in saved) {
          if (_records.values.any(
            (record) => record.subtitles.any(
              (current) => _sameMediaPath(current.path, subtitle.path),
            ),
          )) {
            continue;
          }
          try {
            await File(subtitle.path).delete();
          } catch (_) {}
        }
      }
    }
    // Something failed after the tracks were offered: nothing was committed.
    return (offered: offered.length, saved: <OfflineSubtitle>[]);
  }

  /// Publish a public copy of saved subtitles so file-browser-launched players
  /// can discover them beside videos in Downloads. The private originals remain
  /// the app's playback/handoff source. WebVTT is converted only for the public
  /// copy because MX Player's local subtitle scanner expects common sidecar
  /// formats such as SRT.
  Future<void> _publishExternalSubtitles(DownloadRecord rec) async {
    if (_disposed || !Platform.isAndroid || isAppleTv) return;
    final current = _records[rec.id] ?? rec;
    if (current.status != DownloadStatus.done ||
        current.filePath == null ||
        !_publishingExternalSubtitles.add(current.id)) {
      return;
    }
    final processedPaths = current.subtitles.map((s) => s.path).toSet();

    Directory? stagingDir;
    try {
      final videoPath = current.filePath!;
      final privateStorage = await getApplicationDocumentsDirectory();
      final destination = externalSubtitleDestination(
        videoPath: videoPath,
        privateStorageRoot: privateStorage.path,
        locationUri: _downloadPrefs.locationUri,
      );
      if (destination == ExternalSubtitleDestination.privateStorage) {
        return;
      }
      final safTreeUri =
          externalSubtitleTreeUri(videoPath) ??
          (_downloadPrefs.locationUri?.startsWith('content://') == true
              ? _downloadPrefs.locationUri
              : null);
      if (destination == ExternalSubtitleDestination.safTree &&
          safTreeUri == null) {
        return;
      }
      final directory = '$_sharedDir/${_safe(current.showTitle)}';
      final temp = await getTemporaryDirectory();
      stagingDir = Directory(
        '${temp.path}/external_subtitles/${_safe(current.id)}',
      );
      await stagingDir.create(recursive: true);

      final duplicateLangs = <String, int>{};
      for (final subtitle in current.subtitles) {
        final safeLang = subtitle.lang.trim().replaceAll(
          RegExp(r'[^A-Za-z0-9_-]'),
          '_',
        );
        duplicateLangs[safeLang] = (duplicateLangs[safeLang] ?? 0) + 1;
      }
      final seenLangs = <String, int>{};

      for (final subtitle in current.subtitles) {
        if (subtitle.publicPath != null &&
            await _publicSubtitleExists(subtitle.publicPath!)) {
          continue;
        }
        final source = File(subtitle.path);
        if (!await source.exists()) continue;

        final safeLang = subtitle.lang.trim().replaceAll(
          RegExp(r'[^A-Za-z0-9_-]'),
          '_',
        );
        final index = (seenLangs[safeLang] ?? 0) + 1;
        seenLangs[safeLang] = index;
        final ext = publicSubtitleExtension(subtitle.path);
        var filename = externalSubtitleFileName(
          videoPath: videoPath,
          language: subtitle.lang,
          extension: ext,
        );
        if ((duplicateLangs[safeLang] ?? 0) > 1) {
          final dot = filename.lastIndexOf('.');
          filename =
              '${filename.substring(0, dot)}_$index${filename.substring(dot)}';
        }

        final staged = File('${stagingDir.path}/$filename');
        final sourceBytes = await source.readAsBytes();
        if (subtitle.path.toLowerCase().endsWith('.vtt')) {
          final converted = webVttToSrt(
            utf8.decode(sourceBytes, allowMalformed: true),
          );
          if (converted.isEmpty) continue;
          await staged.writeAsString(converted, flush: true);
        } else {
          await staged.writeAsBytes(sourceBytes, flush: true);
        }

        String? publicPath;
        if (destination == ExternalSubtitleDestination.besideVideo) {
          final target = File('${File(videoPath).parent.path}/$filename');
          try {
            if (await target.exists()) await target.delete();
            publicPath = (await staged.copy(target.path)).path;
          } catch (_) {}
        } else if (destination == ExternalSubtitleDestination.safTree) {
          publicPath = await _moveIntoTree(
            staged.path,
            safTreeUri!,
            filename,
            mimeType: _subtitleMimeType(ext),
          );
        } else {
          // Android assigns an indexed name when a MediaStore item with the
          // same name already exists. Remove it first so re-downloads keep one
          // predictable filename next to the episode.
          String? existing;
          try {
            existing = await _fileDownloader.pathInSharedStorage(
              staged.path,
              SharedStorage.downloads,
              directory: directory,
            );
          } catch (_) {}
          if (existing != null) {
            try {
              await _fileDownloader.uri.deleteFile(Uri.parse(existing));
            } catch (_) {}
          }

          publicPath = await _fileDownloader.moveFileToSharedStorage(
            staged.path,
            SharedStorage.downloads,
            directory: directory,
            mimeType: _subtitleMimeType(ext),
          );
        }
        if (publicPath == null) continue;

        // The record could have been deleted while MediaStore was writing.
        final latest = _records[current.id];
        if (latest == null || latest.status == DownloadStatus.canceled) {
          await _deleteMediaFile(publicPath);
          return;
        }
        final subtitles = latest.subtitles
            .map(
              (item) => item.path == subtitle.path
                  ? item.copyWith(publicPath: publicPath)
                  : item,
            )
            .toList();
        if (_disposed) return;
        _put(latest.copyWith(subtitles: subtitles));
        notifyListeners();
      }
    } catch (e) {
      AppLogger.instance.log(
        '[download] could not publish subtitle sidecar: $e',
        level: 'W',
      );
    } finally {
      if (stagingDir != null) {
        try {
          if (await stagingDir.exists()) {
            await stagingDir.delete(recursive: true);
          }
        } catch (_) {}
      }
      _publishingExternalSubtitles.remove(rec.id);
    }

    // A subtitle fetch can finish while this publisher is waiting on storage.
    // It will see the in-flight guard and return, so pick up tracks added after
    // the snapshot without retrying a failed publication forever.
    final latest = _records[rec.id];
    if (latest != null &&
        latest.status == DownloadStatus.done &&
        latest.subtitles.any((s) => !processedPaths.contains(s.path))) {
      await _publishExternalSubtitles(latest);
    }
  }

  Future<bool> _publicSubtitleExists(String path) async {
    try {
      if (isUriPath(path)) return await _documentExists(path);
      return await File(path).exists();
    } catch (_) {
      return false;
    }
  }

  String _subtitleMimeType(String extension) => switch (extension) {
    '.srt' => 'application/x-subrip',
    '.vtt' => 'text/vtt',
    '.ass' || '.ssa' => 'text/x-ssa',
    _ => 'application/octet-stream',
  };

  // ── Controls ───────────────────────────────────────────────────────────────

  Future<void> pause(DownloadRecord rec) async {
    final current = _records[rec.id];
    _promoteWhenQueued.remove(rec.id);
    // Windows: anything still waiting for a slot (or resolving its source)
    // can be held back (dl-6). It leaves the FIFO and Resume re-resolves it.
    // Local-audio work keeps its own branch below.
    if (Platform.isWindows &&
        current != null &&
        current.pendingAudioFinalization != true &&
        const {
          DownloadStatus.queued,
          DownloadStatus.resolving,
        }.contains(current.status) &&
        !_tasks.containsKey(rec.id)) {
      _retryScheduler.cancel(rec.id);
      _desktopTransferSlots?.cancelPending(rec.id);
      _put(current.copyWith(status: DownloadStatus.paused));
      notifyListeners();
      return;
    }
    // Windows in-process HLS: mark paused; the stream polls this and stops
    // between segments (dl-5 Pause all).
    if (Platform.isWindows &&
        current != null &&
        current.status == DownloadStatus.downloading &&
        !rec.isTorrent &&
        !_tasks.containsKey(rec.id) &&
        _foregroundHlsAttempts[rec.id]?.storageKey == current.storageKey) {
      _put(current.copyWith(status: DownloadStatus.paused));
      notifyListeners();
      return;
    }
    if (Platform.isWindows && current?.pendingAudioFinalization == true) {
      // Stop a local worker rather than asking a completed HTTP task to pause.
      // Active workers release their lease after cleanup; queued ones leave FIFO.
      _pendingAudioResumes.remove(rec.id);
      _desktopTransferSlots?.cancelPending(rec.id);
      _put(current!.copyWith(status: DownloadStatus.paused));
      notifyListeners();
      return;
    }
    if (rec.isTorrent) {
      try {
        await _torrentSvc.pause(rec.id);
      } catch (_) {}
      _put(rec.copyWith(status: DownloadStatus.paused));
      notifyListeners();
      return;
    }
    final t = _tasks[rec.id];
    if (t != null) await _fileDownloader.pause(t);
  }

  Future<void> resume(DownloadRecord rec) async {
    // A user resume starts the network give-up counts afresh.
    _networkStrikes.remove(rec.id);
    _linkRefreshes.remove(rec.id);
    if (Platform.isWindows && !rec.isTorrent) await _awaitDesktopRecovery();
    // A paused in-process HLS stream must finish winding down (and free its
    // slot) before it can be started again.
    final winding = Platform.isWindows ? _foregroundHlsAttempts[rec.id] : null;
    if (winding != null && winding.storageKey == rec.storageKey) {
      await winding.done;
    }
    if (Platform.isWindows && !_ownsDownloadGeneration(rec)) return;
    // Resume only what is still paused; a newer state (cancel, retry) wins.
    if (Platform.isWindows &&
        winding != null &&
        _records[rec.id]?.status != DownloadStatus.paused) {
      return;
    }
    if (Platform.isWindows && _records[rec.id]?.retryAt != null) {
      final waiting = _records[rec.id]!.copyWith(status: DownloadStatus.queued);
      await _box.put(waiting.id, waiting.toMap());
      if (!_ownsDownloadGeneration(waiting)) return;
      _records[waiting.id] = waiting;
      _armPendingRetry(waiting);
      notifyListeners();
      return;
    }
    if (rec.isTorrent) {
      try {
        await _torrentSvc.resume(rec.id);
      } catch (_) {}
      _put(rec.copyWith(status: DownloadStatus.downloading));
      notifyListeners();
      return;
    }
    if (Platform.isWindows && rec.pendingAudioFinalization) {
      await _resumeLocalAudio(rec);
      return;
    }
    final t = _tasks[rec.id];
    if (t != null) {
      if (Platform.isWindows && await _hostCooldownBlocks(rec, t.url)) return;
      final lease = Platform.isWindows ? await _acquireSlot(rec.id) : null;
      if (Platform.isWindows && lease == null) return;
      if (_isCanceled(rec.id)) {
        lease?.release();
        return;
      }
      if (Platform.isWindows && await _hostCooldownBlocks(rec, t.url)) {
        lease?.release();
        return;
      }
      var started = false;
      try {
        started = await _fileDownloader.resume(t);
        if (!started) lease?.release();
      } catch (_) {
        lease?.release();
        rethrow;
      }
      // Windows: the engine lost its in-memory resume data (or the server
      // never offered it). Start a fresh attempt; it carries on from the
      // saved `.dlpart` bytes with a Range request when they are valid.
      if (!started &&
          Platform.isWindows &&
          _ownsDownloadGeneration(rec) &&
          _records[rec.id]?.status == DownloadStatus.paused) {
        _tasks.remove(rec.id);
        await _resolveAndEnqueue(
          (_records[rec.id] ?? rec).copyWith(status: DownloadStatus.queued),
        );
      }
    } else {
      // Task object lost (e.g. after restart) — re-resolve and enqueue.
      await _resolveAndEnqueue(rec.copyWith(status: DownloadStatus.queued));
    }
  }

  /// Resume only an explicitly checkpointed, complete local file. This shares
  /// transfer capacity and must not resolve providers or reuse expired URLs.
  Future<void> _resumeLocalAudio(DownloadRecord rec) async {
    if (_records[rec.id]?.pendingAudioFinalization != true) return;
    if (_finalizingFiles.contains(rec.id)) {
      // Remember a rapid resume while the paused worker is still cleaning up.
      if (_records[rec.id]?.status == DownloadStatus.paused) {
        _pendingAudioResumes.add(rec.id);
      }
      return;
    }
    if (_desktopSlots.contains(rec.id) || _isCanceled(rec.id) || _disposed) {
      return;
    }
    _put(rec.copyWith(status: DownloadStatus.queued, error: () => null));
    notifyListeners();
    final lease = await _acquireSlot(rec.id);
    if (lease == null) return;
    final finished = Completer<void>();
    _finalizationDone[rec.id] = finished;
    _finalizingFiles.add(rec.id);
    try {
      if (_disposed || _isCanceled(rec.id)) return;
      final path = rec.filePath;
      final recovery = path == null
          ? null
          : await FileAudioTransaction.recover(path);
      if (_disposed || _isCanceled(rec.id)) return;
      if (recovery != null || path == null || !await File(path).exists()) {
        _put(
          rec.copyWith(
            status: DownloadStatus.failed,
            error: () =>
                recovery ??
                'The downloaded file is missing. Retry to download it again.',
          ),
        );
        return;
      }
      if (await _selectLocalAudio(rec, path)) await _markDone(rec, path);
    } finally {
      _finalizingFiles.remove(rec.id);
      lease.release();
      _finalizationDone.remove(rec.id);
      finished.complete();
      _restartRequestedAudio(rec.id);
      if (!_disposed) notifyListeners();
    }
  }

  /// A stable episode ID may be reused only after its former media operation
  /// has stopped touching files and released its lease. Cancellation remains
  /// visible while callers wait, so a replacement cannot revive the old worker.
  Future<bool> _waitForFinalization(String id) async {
    while (!_disposed) {
      final deleting = _deletionDone[id];
      if (deleting != null) {
        await deleting.future;
        continue;
      }
      final finished = _finalizationDone[id];
      if (finished != null) {
        await finished.future;
        continue;
      }
      return true;
    }
    return false;
  }

  /// Start one remembered resume only after the former worker released its
  /// lease. A later Pause, Cancel, disposal or deletion revokes this request.
  void _restartRequestedAudio(String id) {
    if (!_pendingAudioResumes.remove(id) || _disposed) return;
    final rec = _records[id];
    if (rec?.status != DownloadStatus.paused ||
        !rec!.pendingAudioFinalization) {
      return;
    }
    unawaited(_resumeLocalAudio(rec));
  }

  /// Re-download a failed record from scratch: forget any stale mirror list,
  /// clear the error, and resolve a fresh source. No-op for done/active
  /// downloads and for torrents (those are re-added from the detail screen).
  Future<void> retry(DownloadRecord rec) async {
    if (_records[rec.id]?.isActive == true) return;
    if (Platform.isWindows && !await _waitForFinalization(rec.id)) return;
    final current = _records[rec.id];
    if (current == null) return;
    rec = current;
    if (rec.isTorrent || rec.status == DownloadStatus.done || rec.isActive) {
      return;
    }
    _candidates.remove(rec.id); // resolve fresh mirrors
    _networkStrikes.remove(rec.id);
    _linkRefreshes.remove(rec.id);
    // Windows HLS with saved progress: keep the same storage key (and so the
    // same file name and folder) so Retry carries on from the saved segment.
    // A new key is used only when there is nothing to carry on from.
    final hlsOutput = Platform.isWindows ? _windowsHlsOutputOrNull(rec) : null;
    final hlsCarryOn =
        hlsOutput != null &&
        rec.filePath == null &&
        !rec.pendingAudioFinalization &&
        await HlsDownloader.hasResumableProgress(hlsOutput);
    // A direct-file download with saved bytes keeps its name the same way,
    // so the next attempt continues them with a Range request.
    final carryOn =
        hlsCarryOn ||
        (Platform.isWindows &&
            !rec.pendingAudioFinalization &&
            await _hasDirectPartial(rec));
    // Changed while the disk was checked (another retry, cancel, delete).
    final latest = _records[rec.id];
    if (latest == null ||
        latest.status != rec.status ||
        latest.storageKey != rec.storageKey) {
      return;
    }
    // A new storage key means a new file name, so leftovers under the old
    // name (a partial with no progress file, say) would never be cleaned.
    // Not awaited here: the new run writes under the new name, and a direct
    // file's chunk partials (named by the record id) are only started once
    // this clean-up is done (_enqueueTaskNow waits for it).
    if (hlsOutput != null && !carryOn) {
      unawaited(HlsDownloader.discardPartial(hlsOutput));
    }
    if (Platform.isWindows && !carryOn) {
      unawaited(_discardDirectPartial(rec));
    }
    await _resolveAndEnqueue(
      rec.copyWith(
        status: DownloadStatus.queued,
        storageKey: Platform.isWindows && !carryOn
            ? _randomNonce()
            : rec.storageKey,
        downloadRoot: Platform.isWindows && !carryOn
            ? _downloadPrefs.locationUri
            : rec.downloadRoot,
        error: () => null,
        pendingAudioFinalization: false,
        filePath: () => null,
        retainedMediaPaths: {
          ...rec.retainedMediaPaths,
          if (rec.filePath != null) rec.filePath!,
        }.toList(),
      ),
    );
  }

  /// Joins the Windows slot queue for [id], jumping to the front when the
  /// user asked for it with 'Download next' before it was waiting (dl-6).
  Future<TransferLease?> _acquireSlot(String id) {
    final pending = _desktopSlots.acquire(id);
    // acquire() registers the waiter synchronously, so it can move now.
    if (_promoteWhenQueued.remove(id)) {
      _desktopSlots.moveToFront(id);
      notifyListeners();
    }
    return pending;
  }

  /// 'Download next' (dl-6): puts [r] at the front of the Windows queue so
  /// it starts as soon as a slot frees up. A paused or failed item is
  /// resumed / retried and promoted once it joins the queue; one still
  /// resolving its source is promoted when it gets there.
  Future<void> moveToFront(DownloadRecord r) async {
    if (!Platform.isWindows || r.isTorrent) return;
    final current = _records[r.id];
    if (current == null) return;
    if (_desktopTransferSlots?.moveToFront(r.id) == true) {
      notifyListeners();
      return;
    }
    switch (current.status) {
      case DownloadStatus.queued:
      case DownloadStatus.resolving:
        _promoteWhenQueued.add(r.id);
      case DownloadStatus.paused:
        _promoteWhenQueued.add(r.id);
        await resume(current);
      case DownloadStatus.failed:
        _promoteWhenQueued.add(r.id);
        await retry(current);
      default:
        // Running, finished or canceled: nothing to reorder.
        break;
    }
  }

  /// Pauses every running or waiting download (dl-5, tray 'Pause all').
  /// Waiting items go first so freed slots are not handed to them.
  Future<int> pauseAll() async {
    final records = _records.values.toList();
    final waiting = records.where(
      (r) =>
          r.status == DownloadStatus.queued ||
          r.status == DownloadStatus.resolving,
    );
    final running = records.where(
      (r) => r.status == DownloadStatus.downloading,
    );
    var count = 0;
    for (final r in [...waiting, ...running]) {
      try {
        await pause(r);
        count++;
      } catch (_) {
        // One stubborn task must not stop the rest from pausing.
      }
    }
    if (!_disposed) notifyListeners();
    return count;
  }

  /// Resumes every paused download, oldest first so the queue keeps its
  /// order (dl-5). Resumes run detached: each waits for its own slot.
  Future<int> resumeAll() async {
    final paused =
        _records.values.where((r) => r.status == DownloadStatus.paused).toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final r in paused) {
      unawaited(resume(r).catchError((Object _) {}));
    }
    return paused.length;
  }

  /// Retries every failed (non-torrent) download, oldest first (dl-5).
  Future<int> retryFailed() async {
    final failed =
        _records.values
            .where(
              (r) =>
                  r.status == DownloadStatus.failed &&
                  !r.isTorrent &&
                  !_isHiddenLink(r),
            )
            .toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final r in failed) {
      unawaited(retry(r).catchError((Object _) {}));
    }
    return failed.length;
  }

  Future<void> cancel(DownloadRecord rec) async {
    _retryScheduler.cancel(rec.id);
    final nativeLease =
        _tasks.containsKey(rec.id) && !_finalizingFiles.contains(rec.id)
        ? _desktopTransferSlots?.activeLease(rec.id)
        : null;
    _candidates.remove(rec.id); // user stopped it — don't auto-advance mirrors
    // Mark canceled FIRST so any in-flight resolve/update sees it and bails
    // (otherwise a resolve finishing after cancel would re-enqueue, leaving the
    // tile stuck "loading" despite saying canceled).
    _put(rec.copyWith(status: DownloadStatus.canceled, progress: 0));
    notifyListeners();
    if (rec.isTorrent) {
      try {
        await _torrentSvc.cancel(rec.id);
      } catch (_) {}
      torrentProgress.remove(rec.id);
      nativeLease?.release();
      _tasks.remove(rec.id);
      return;
    }
    _desktopTransferSlots?.cancelPending(rec.id);
    _mp4Queue.removeTasksWithIds([rec.id]); // drop it if still waiting in line
    try {
      await _fileDownloader.cancelTaskWithId(
        rec.id,
      ); // direct-file task (if enqueued/running)
    } catch (_) {}
    if (!isAppleTv) {
      try {
        await (await DownloadService.jobJournal()).remove(rec.id);
      } catch (_) {}
      try {
        DownloadService.instance.invoke('cancel', {
          'id': rec.id,
        }); // HLS job (if any)
      } catch (_) {}
    }
    nativeLease?.release();
    _tasks.remove(rec.id);
    // A paused or waiting Windows HLS job has no worker to clean up after
    // it, so its saved partial goes here (after any running attempt stops).
    unawaited(_discardHlsPartial(rec));
    // The same for a direct-file download's saved bytes.
    unawaited(_discardDirectPartial(rec));
  }

  /// True while the user has this record paused (stops in-process HLS).
  bool _pausedByUser(String id) =>
      _records[id]?.status == DownloadStatus.paused;

  bool _isCanceled(String id) =>
      _records[id]?.status == DownloadStatus.canceled ||
      !_records.containsKey(id); // deleted

  /// Cancel (if active) and forget the record + delete the saved file.
  Future<void> delete(DownloadRecord rec) async {
    if (!Platform.isWindows) return _deleteRecord(rec);
    if (_disposed) return;
    final retiring = _deletionDone[rec.id];
    if (retiring != null) {
      await retiring.future;
      return;
    }
    final current = _records[rec.id];
    // Confirmation may outlive a retry/new download with the same stable ID.
    if (current == null || current.storageKey != rec.storageKey) return;
    final finished = Completer<void>();
    _deletionDone[rec.id] = finished;
    try {
      await _deleteRecord(current);
    } finally {
      _deletionDone.remove(rec.id);
      finished.complete();
    }
  }

  /// Executes one deletion while its Windows ID barrier prevents replacement.
  Future<void> _deleteRecord(DownloadRecord rec) async {
    _retryScheduler.cancel(rec.id);
    final nativeLease =
        _tasks.containsKey(rec.id) && !_finalizingFiles.contains(rec.id)
        ? _desktopTransferSlots?.activeLease(rec.id)
        : null;
    _candidates.remove(rec.id);
    _promoteWhenQueued.remove(rec.id);
    _desktopTransferSlots?.cancelPending(rec.id);
    final current = _records[rec.id];
    // Deleting a finished episode on Windows sends its files to the Recycle
    // Bin so a misclick can be undone from Explorer (dl-2). Partial files of
    // unfinished downloads are still removed for good.
    // A failed entry can own a whole file too (its file was away, or only its
    // audio choice is unfinished); that one is recycled as well.
    final target = current ?? rec;
    final recycle =
        recycleDownloadDeletes &&
        (target.status == DownloadStatus.done ||
            target.isSavedFileAway ||
            (target.status == DownloadStatus.failed &&
                target.pendingAudioFinalization));
    // Older copies kept during a re-download are always whole files.
    final older = {...rec.olderMediaPaths, ...?current?.olderMediaPaths};
    if (current != null && current.status != DownloadStatus.canceled) {
      // Stop late callbacks/resolvers before cleanup awaits give them a chance
      // to persist progress or completion over the delete operation.
      _put(current.copyWith(status: DownloadStatus.canceled, progress: 0));
      notifyListeners();
    }
    if (rec.isTorrent) {
      try {
        await _torrentSvc.cancel(rec.id);
      } catch (_) {}
      torrentProgress.remove(rec.id);
    }
    try {
      await _fileDownloader.cancelTaskWithId(rec.id);
    } catch (_) {}
    if (!isAppleTv) {
      try {
        await (await DownloadService.jobJournal()).remove(rec.id);
      } catch (_) {}
      try {
        DownloadService.instance.invoke('cancel', {
          'id': rec.id,
        }); // stop HLS job
      } catch (_) {}
    }
    nativeLease?.release();
    _tasks.remove(rec.id);
    // Windows HLS: the saved partial and its progress file go too.
    unawaited(_discardHlsPartial(current ?? rec));
    // Windows direct file: its saved bytes and chunk partials go as well.
    unawaited(_discardDirectPartial(current ?? rec));
    // Remove any saved subtitle sidecar files too.
    for (final s in rec.subtitles) {
      try {
        final f = File(s.path);
        if (recycle) {
          // Sidecars go to the Recycle Bin with their episode (dl-2).
          await deleteDownloadedFile(f);
        } else if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
      if (s.publicPath != null) {
        await _deleteMediaFile(s.publicPath, recycle: recycle);
      }
    }
    // Delete the actual media file on disk. Two cases:
    //  • SAF custom folder → a content:// URI, removed via UriUtils.
    //  • Default download (public Download/Zangetsu) → a plain file path the
    //    app owns. Previously ONLY the content:// case was handled, so default
    //    downloads left the file on disk (the "still in the folder" bug). Delete
    //    it directly; if scoped storage blocks the raw delete, fall back to the
    //    plugin's native (MediaStore-aware) delete. Then drop the empty show dir.
    for (final path in {
      rec.filePath,
      current?.filePath,
      ...older,
    }.whereType<String>()) {
      await _deleteUnreferencedMedia(
        path,
        rec.id,
        recycle: recycle || (recycleDownloadDeletes && older.contains(path)),
      );
    }
    _records.remove(rec.id);
    _keptForShowLink.remove(rec.id);
    // Forget its in-memory progress and speed (dl-5 / dl-7).
    _unsavedProgress.remove(rec.id);
    _lastProgressSave.remove(rec.id);
    _liveStats.remove(rec.id);
    _rateEstimators.remove(rec.id);
    _progressNotifiers.remove(rec.id);
    await _box.delete(rec.id);
    if (_registeredBackgroundWork) DesktopBackgroundWork.notifyChanged();
    notifyListeners();
  }

  /// Delete every download in [recs] — a whole show group in one go. Cancels
  /// active ones, removes the records + files. Best-effort per item (one
  /// failure never blocks the rest); snapshots first since [delete] mutates the
  /// record map as it goes.
  Future<void> deleteAll(Iterable<DownloadRecord> recs) async {
    for (final r in recs.toList()) {
      try {
        await delete(r);
      } catch (_) {}
    }
    notifyListeners();
  }

  static const MethodChannel _deviceChannel = MethodChannel(
    'com.spyou.watch_app/device',
  );

  /// Does a SAF `content://` download still exist? Checked natively via
  /// DocumentFile (Dart can't stat a content:// URI). Returns true on any
  /// uncertainty so a valid download is never wrongly pruned.
  Future<bool> _documentExists(String uri) async {
    try {
      final r = await _deviceChannel.invokeMethod<bool>('documentExists', {
        'uri': uri,
      });
      return r ?? true;
    } catch (_) {
      return true;
    }
  }

  /// Byte size of a SAF content:// document (-1 if unknown), via native
  /// DocumentFile — Dart can't stat a content:// URI.
  Future<int> _documentSize(String uri) async {
    try {
      final r = await _deviceChannel.invokeMethod<int>('documentSize', {
        'uri': uri,
      });
      return r ?? -1;
    } catch (_) {
      return -1;
    }
  }

  /// Move a finished local file into a user-picked SAF tree (via native
  /// DocumentFile — works without a foreground activity). Returns the new
  /// content:// URI, or null on failure so the caller keeps the local path.
  Future<String?> _moveIntoTree(
    String localPath,
    String treeUri,
    String filename, {
    String mimeType = 'video/mp4',
  }) async {
    try {
      return await _deviceChannel.invokeMethod<String>('moveIntoTree', {
        'localPath': localPath,
        'treeUri': treeUri,
        'filename': filename,
        'mimeType': mimeType,
      });
    } catch (_) {
      return null;
    }
  }

  /// Reconcile the list with disk: drop `done` records whose file was removed
  /// OUTSIDE the app (a file manager), so the UI can't show phantom downloads.
  /// Handles BOTH default downloads (plain file path — a cheap `exists` syscall)
  /// and custom-folder SAF downloads (content:// — via native DocumentFile).
  /// Skips in-flight records; emits a single [notifyListeners] if anything went.
  // ponytail: deliberately reads ONLY rec.filePath — never DownloadPrefs, and
  // never moves a file. That is what makes flipping keepPrivate safe for a user
  // with 20 finished public downloads: their records still stat true and
  // survive untouched. Do NOT "improve" this by consulting keepPrivate here to
  // migrate them. Relocating existing files needs per-file copy, progress,
  // failure rollback and record rewriting; it is a separate feature, and the
  // toggle says "applies to new downloads" for exactly this reason.
  Future<void> pruneMissing() async {
    if (_disposed) return;
    final gone = <DownloadRecord>[];
    // Downloads that finished before the size was recorded on completion. They
    // sat at "0 B" forever and dragged the storage total down with them, so
    // measure them here — this already stats every file, so it costs nothing
    // extra. Collected and applied after the loop rather than written inline,
    // to avoid mutating the map being iterated.
    final measured = <DownloadRecord>[];
    // A file check yields to user actions: never mutate an entry replaced since
    // this snapshot, even when its stable ID and storage generation match.
    final snapshot = _records.values.toList();
    for (final rec in snapshot) {
      if (_disposed) return;
      final missing =
          Platform.isWindows &&
          rec.status == DownloadStatus.failed &&
          rec.error == missingSavedDownloadMessage;
      if (rec.status != DownloadStatus.done && !missing) continue;
      final fp = rec.filePath;
      if (fp == null || fp.isEmpty) continue;
      try {
        if (isUriPath(fp)) {
          if (!await _documentExists(fp)) gone.add(rec);
          continue;
        }
        final f = File(fp);
        if (await f.exists()) {
          if (missing) {
            measured.add(
              rec.copyWith(
                status: DownloadStatus.done,
                bytesTotal: await sizeOf(fp) ?? rec.bytesTotal,
                error: () => null,
              ),
            );
          } else if (rec.bytesTotal <= 0) {
            final len = await sizeOf(fp);
            if (len != null) measured.add(rec.copyWith(bytesTotal: len));
          }
          continue; // file present → keep
        }
        // Storage is "available" if ANY ancestor dir still exists (walk up), so
        // a missing file means it was deleted — not that the volume is unmounted.
        var storageOk = false;
        var d = f.parent;
        for (var i = 0; i < 8; i++) {
          if (await d.exists()) {
            storageOk = true;
            break;
          }
          final up = d.parent;
          if (up.path == d.path) break;
          d = up;
        }
        if (storageOk) gone.add(rec);
      } catch (_) {}
    }
    if (measured.isNotEmpty) {
      for (final rec in measured) {
        final original = snapshot.firstWhere((r) => r.id == rec.id);
        if (_disposed) return;
        if (!identical(_records[rec.id], original)) continue;
        _put(rec);
      }
      notifyListeners();
    }
    if (gone.isEmpty) return;
    for (final original in gone) {
      if (_disposed) return;
      final id = original.id;
      if (!identical(_records[id], original)) continue;
      if (Platform.isWindows) {
        final current = original;
        // Keep identity, original path and progress across updates/offline drives.
        // Reappearing files can be recognized instead of losing the only index.
        final missing = current.copyWith(
          status: DownloadStatus.failed,
          error: () => missingSavedDownloadMessage,
        );
        // Publish before awaiting storage so a later user action wins in both
        // memory and ordered Hive writes; never overwrite it after the await.
        _records[id] = missing;
        await _box.put(id, missing.toMap());
        if (_disposed) return;
        continue;
      }
      _records.remove(id);
      _candidates.remove(id);
      _tasks.remove(id);
      await _box.delete(id);
    }
    notifyListeners();
  }

  // ── Update stream ──────────────────────────────────────────────────────────

  /// Task equality compares stable IDs only, so callbacks need an attempt tag.
  /// Legacy restored tasks without our tag retain their serialized identity.
  static bool _sameNativeAttempt(Task active, Task incoming) {
    if (active.metaData.startsWith('zangetsu-attempt:')) {
      return active.metaData == incoming.metaData;
    }
    return active.url == incoming.url &&
        active.filename == incoming.filename &&
        active.directory == incoming.directory &&
        active.taskType == incoming.taskType &&
        active.creationTime.millisecondsSinceEpoch ==
            incoming.creationTime.millisecondsSinceEpoch;
  }

  /// Random, non-secret nonce survives native queue/retry serialization.
  static String _nativeAttemptToken() => 'zangetsu-attempt:${_randomNonce()}';

  /// Independent non-secret identifiers for file generations/native attempts.
  static String _randomNonce() {
    final random = Random.secure();
    return base64Url.encode(List<int>.generate(18, (_) => random.nextInt(256)));
  }

  Future<void> _onUpdate(TaskUpdate update) async {
    final id = update.task.taskId;
    if (Platform.isWindows) {
      // Restored native inventory defines ownership before callbacks are read.
      try {
        await _awaitDesktopRecovery();
      } catch (_) {
        return;
      }
      if (_disposed) return;
      final active = _tasks[id];
      if (active == null || !_sameNativeAttempt(active, update.task)) return;
      // HTTP callbacks no longer own media processing or published files.
      if (_finalizingFiles.contains(id) ||
          _records[id]?.status == DownloadStatus.done) {
        return;
      }
    }

    // Capture the attempt's lease before any cooldown persistence await. An
    // old callback must never release a new same-ID replacement's capacity.
    final terminalLease = Platform.isWindows
        ? _desktopTransferSlots?.activeLease(id)
        : null;
    if (Platform.isWindows &&
        update is TaskStatusUpdate &&
        const {
          TaskStatus.failed,
          TaskStatus.notFound,
          TaskStatus.canceled,
          TaskStatus.paused,
        }.contains(update.status)) {
      // Publish the host deadline before releasing capacity to a waiting job.
      // The downloader normalizes response-header names to lowercase.
      if (update.status == TaskStatus.failed ||
          update.status == TaskStatus.notFound) {
        final exception = update.exception;
        final code =
            update.responseStatusCode ??
            (exception is TaskHttpException
                ? exception.httpResponseCode
                : null);
        if (isDownloadRateLimit(exception?.description, statusCode: code)) {
          final uri = Uri.tryParse(update.task.url);
          if (uri != null) {
            try {
              await _rememberDownloadHostCooldown(
                uri,
                update.responseHeaders?['retry-after'],
              );
              final waiting = _records[id];
              if (waiting != null) {
                await _queueHostRetry(waiting, uri, received429: true);
              }
              terminalLease?.release();
              return;
            } catch (_) {
              // A storage failure must not strand the transfer lease or hide429.
              AppLogger.instance.log(
                '[download] Could not save host cooldown',
                level: 'E',
              );
            }
          }
        }
      }
      terminalLease?.release();
    }
    final rec = _records[id];
    if (rec == null) {
      if (update is TaskStatusUpdate && update.status == TaskStatus.complete) {
        _desktopSlots.release(id);
      }
      return;
    }
    // Ignore late updates for a download the user canceled/deleted, so a
    // trailing progress/running event can't flip it back to "downloading".
    if (rec.status == DownloadStatus.canceled) {
      _desktopSlots.release(id);
      return;
    }
    if (_finalizingFiles.contains(id)) return;

    if (update is TaskProgressUpdate) {
      if (update.progress >= 0) {
        // Throttled save/notify plus the native speed + time left (dl-5/7).
        // networkSpeed is MB/s (bytes per microsecond); negatives = unknown.
        _putProgress(
          rec.copyWith(
            status: DownloadStatus.downloading,
            progress: update.progress,
            bytesTotal: update.expectedFileSize > 0
                ? update.expectedFileSize
                : null,
          ),
          bytesPerSecond: update.networkSpeed > 0
              ? update.networkSpeed * 1000000
              : null,
          timeLeft: update.timeRemaining.isNegative
              ? null
              : update.timeRemaining,
        );
      }
      return;
    }

    if (update is TaskStatusUpdate) {
      switch (update.status) {
        case TaskStatus.enqueued:
          _put(rec.copyWith(status: DownloadStatus.queued));
        case TaskStatus.running:
          _put(rec.copyWith(status: DownloadStatus.downloading));
        case TaskStatus.paused:
          _put(rec.copyWith(status: DownloadStatus.paused));
        case TaskStatus.complete:
          final lease = _desktopSlots.activeLease(id);
          final finished = Completer<void>();
          _finalizationDone[id] = finished;
          _finalizingFiles.add(id);
          try {
            await _finish(rec, update.task as DownloadTask, update.mimeType);
          } finally {
            _finalizingFiles.remove(id);
            lease?.release();
            _finalizationDone.remove(id);
            finished.complete();
            _restartRequestedAudio(id);
          }
        case TaskStatus.canceled:
          _put(rec.copyWith(status: DownloadStatus.canceled));
        case TaskStatus.notFound:
        case TaskStatus.failed:
          final exception = update.exception;
          final httpCode =
              update.responseStatusCode ??
              (exception is TaskHttpException
                  ? exception.httpResponseCode
                  : null);
          final rateLimited = isDownloadRateLimit(
            exception?.description,
            statusCode: httpCode,
          );
          final failureMessage = downloadFailureMessage(
            exception?.description,
            statusCode: httpCode,
          );
          // Windows: the connection failed, not the file. Neither the
          // one-connection fallback nor the next mirror would help while the
          // network is down; wait for it (woken on reconnect), then start
          // again with the same file name. Capped so a host that is really
          // down still reaches the normal fallbacks.
          if (!rateLimited &&
              Platform.isWindows &&
              update.status == TaskStatus.failed &&
              (networkOffline() || exception is TaskConnectionException)) {
            final strikes = (_networkStrikes[rec.id] ?? 0) + 1;
            _networkStrikes[rec.id] = strikes;
            if (networkOffline() || strikes <= _networkStrikeLimit) {
              AppLogger.instance.log(
                '[download] MP4 network-wait — ${rec.showTitle} · '
                '${rec.episodeTitle} [${rec.quality}]',
                level: 'W',
              );
              await _queueNetworkWait(rec);
              return;
            }
          }
          if (!rateLimited &&
              Platform.isWindows &&
              update.task is ParallelDownloadTask &&
              _singleConnectionIds.add(rec.id)) {
            // A host can change range behavior after probing. Retry this same
            // selected stream once without chunks before trying other mirrors.
            await _enqueueTaskFor(
              rec,
              VideoSource(
                url: update.task.url,
                headers: update.task.headers,
                container: SourceContainer.mp4,
              ),
            );
            return;
          }
          AppLogger.instance.log(
            '[download] MP4 ${update.status.name} — ${rec.showTitle} · '
            '${rec.episodeTitle} [${rec.quality}]: '
            '$failureMessage',
            level: 'E',
          );
          if (!rateLimited && await _tryNext(rec)) return; // avoid retry storms
          _put(
            rec.copyWith(
              status: DownloadStatus.failed,
              error: () => failureMessage,
            ),
          );
        case TaskStatus.waitingToRetry:
          _put(rec.copyWith(status: DownloadStatus.downloading));
      }
      // Finalization can finish after the UI has replaced this manager.
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _finish(
    DownloadRecord rec,
    DownloadTask task,
    String? mimeType,
  ) async {
    String? path;

    if (task is UriDownloadTask) {
      // Custom-folder download: the file streamed straight into the user's
      // picked SAF folder, so it's already published as a content:// URI.
      path = task.fileUri?.toString();
      if (path == null) {
        _desktopSlots.release(rec.id);
        if (await _tryNext(rec)) return;
        _put(
          rec.copyWith(
            status: DownloadStatus.failed,
            error: () => "Couldn't save to the chosen folder",
          ),
        );
        notifyListeners();
        return;
      }
      // Same content-guard as the default path, but via a native size check
      // (Dart can't stat content://). A tiny file is a stub, NOT a video — e.g.
      // MovieBox streams DASH and hands back a ~95 KB `.mpd` manifest. Bin it and
      // try the next mirror; only reject on a CONFIDENT small size (>0), so an
      // unknown size (-1) never discards a real download.
      final size = await _documentSize(path);
      if (size > 0 && size < 524288) {
        try {
          await _fileDownloader.uri.deleteFile(Uri.parse(path));
        } catch (_) {}
        _desktopSlots.release(rec.id);
        if (await _tryNext(rec)) return;
        _put(
          rec.copyWith(
            status: DownloadStatus.failed,
            error: () =>
                "This source can't be downloaded (stream-only / DASH) — "
                'try a different server',
          ),
        );
        notifyListeners();
        return;
      }
    } else {
      // Content guard: if the server handed back a web/landing page instead of
      // a video (the 4khdhub HubCloud/gamerxyt case), don't keep it.
      final mt = (mimeType ?? '').toLowerCase();
      final looksHtml = mt.contains('html') || mt.startsWith('text/');
      int size = 0;
      try {
        final f = File(await task.filePath());
        if (await f.exists()) size = await f.length();
        if (looksHtml || (size > 0 && size < 524288)) {
          // <512KB or HTML → not a real video file; bin it and try the next
          // mirror before giving up.
          if (await f.exists()) await f.delete();
          _desktopSlots.release(rec.id);
          if (await _tryNext(rec)) return;
          _put(
            rec.copyWith(
              status: DownloadStatus.failed,
              error: () =>
                  'That server returned a web page, not a video — '
                  'try a different server',
            ),
          );
          return;
        }
      } catch (_) {}

      final subDir = '$_sharedDir/${_safe(rec.showTitle)}';
      final dest = videoDestination(
        keepPrivate: _downloadPrefs.keepPrivate,
        locationUri: _downloadPrefs.locationUri,
      );
      if (Platform.isWindows) {
        path = await task.filePath();
      } else if (dest == VideoDestination.detectedVolume) {
        // Detected drive (USB/SSD/SD): move the file onto that volume.
        path = await _moveToVolume(
          await task.filePath(),
          _downloadPrefs.locationUri!,
          subDir,
        );
      } else if (dest == VideoDestination.publicDownloads) {
        try {
          path = await _fileDownloader.moveToSharedStorage(
            task,
            SharedStorage.downloads,
            directory: subDir,
          );
        } catch (_) {}
      }
      // privateStorage: the temp already lives in app-documents, so there is
      // nothing to move and `path` stays null. safTree is unreachable here — a
      // content:// location makes _enqueueTaskFor build a UriDownloadTask, and
      // that case returns earlier in this method. Either way the fallback below
      // adopts the private path, which is also the move-failure fallback.
      path ??= await task.filePath();
    }

    if (Platform.isWindows &&
        rec.serverPreference?.audioLanguage != null &&
        !await _selectLocalAudio(rec, path)) {
      return;
    }

    _candidates.remove(rec.id); // success — no more fallbacks needed
    // Chunks of an earlier multi-connection attempt are no longer needed.
    if (Platform.isWindows) {
      unawaited(_discardDirectChunks(rec.id));
      // So are DASH parts an earlier mirror of this episode left.
      unawaited(_discardDashParts(rec));
    }
    await _markDone(rec, path);
  }

  /// Windows: removes the saved DASH parts of [rec] (after it finished from
  /// another source). The finished episode itself is never touched.
  Future<void> _discardDashParts(DownloadRecord rec) async {
    try {
      await DesktopDashDownloader.discardLeftovers(
        p.join(_windowsVideoDirectory(rec), '${_mediaFileStem(rec)}.mp4'),
      );
    } catch (_) {
      // Best effort: the parts are hidden from the library anyway.
    }
  }

  /// Finish a complete local file without changing its download identity.
  Future<bool> _selectLocalAudio(DownloadRecord rec, String path) async {
    final language = rec.serverPreference?.audioLanguage;
    if (language == null || language.isEmpty) {
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () =>
              'Saved audio selection is unavailable. Retry to download again.',
        ),
      );
      notifyListeners();
      return false;
    }
    // A complete HTTP transfer is not complete media: select the actual
    // spoken track before publishing success, holding the shared queue lease.
    final checkpoint = rec.copyWith(
      status: DownloadStatus.finalizing,
      progress: 1,
      filePath: () => path,
      pendingAudioFinalization: true,
    );
    _records[rec.id] = checkpoint;
    // This write is awaited exactly once. A failed disk write must not start
    // mutation or be followed by an unhandled fire-and-forget retry.
    try {
      if (_writeAudioCheckpoint != null) {
        await _writeAudioCheckpoint(checkpoint);
      } else {
        await _box.put(rec.id, checkpoint.toMap());
      }
    } catch (_) {
      if (!_disposed && _records[rec.id]?.status == DownloadStatus.finalizing) {
        // Storage is unavailable, so this error is deliberately memory-only.
        _records[rec.id] = checkpoint.copyWith(
          status: DownloadStatus.failed,
          error: () =>
              'Could not save download recovery data. Check storage and resume.',
        );
        notifyListeners();
      }
      return false;
    }
    if (_disposed) return false;
    notifyListeners();
    String? failure;
    try {
      failure = await _fileAudio.finalize(
        path,
        language,
        () =>
            _disposed ||
            _isCanceled(rec.id) ||
            _records[rec.id]?.status == DownloadStatus.paused,
      );
    } catch (_) {
      // Cleanup/decoder failures must not escape an async native callback.
      // Raw diagnostics may include private file paths or signed URLs.
      failure =
          'Audio processing could not finish. Resume or retry this download.';
    }
    // A replacement manager recovers the persisted job. The old instance
    // must neither publish success nor delete recoverable media on disposal.
    if (_disposed) return false;
    if (_isCanceled(rec.id)) {
      await _deleteMediaFile(path);
      final current = _records[rec.id];
      if (current?.status == DownloadStatus.canceled) {
        _put(
          current!.copyWith(
            filePath: () => null,
            pendingAudioFinalization: false,
          ),
        );
      }
      return false;
    }
    // Pausing is resumable and keeps the complete local file and its marker.
    if (_records[rec.id]?.status == DownloadStatus.paused) return false;
    if (failure != null) {
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () => failure,
          filePath: () => path,
          pendingAudioFinalization: true,
        ),
      );
      notifyListeners();
      return false;
    }
    return true;
  }

  // ── Helpers ──────────────────────────────────────────────────────────────

  /// Retry cleanup must not erase a file still owned by another library entry.
  /// [recycle] sends the file to the Windows Recycle Bin (user delete, dl-2).
  Future<void> _deleteUnreferencedMedia(
    String? path,
    String ownerId, {
    bool recycle = false,
  }) async {
    if (path == null || path.isEmpty) return;
    if (_records.values.any(
      (record) =>
          record.id != ownerId &&
          ((record.filePath != null &&
                  _sameMediaPath(record.filePath!, path)) ||
              (record.supersededPath != null &&
                  _sameMediaPath(record.supersededPath!, path)) ||
              record.retainedMediaPaths.any(
                (saved) => _sameMediaPath(saved, path),
              )),
    )) {
      return;
    }
    // An active native transfer owns its destination even before the final
    // filePath has been published on its library record.
    for (final task in _tasks.values.toList()) {
      if (task.taskId == ownerId) continue;
      try {
        if (_sameMediaPath(await task.filePath(), path)) return;
      } catch (_) {
        return; // Unknown transport destination: keep the recoverable copy.
      }
    }
    await _deleteMediaFile(path, recycle: recycle);
  }

  /// Delete a downloaded media file. Two cases:
  ///  • SAF custom folder → a content:// URI, removed via UriUtils.
  ///  • Default download (public Download/Zangetsu) → a plain file path the
  ///    app owns. Previously ONLY the content:// case was handled, so default
  ///    downloads left the file on disk (the "still in the folder" bug). Delete
  ///    it directly; if scoped storage blocks the raw delete, fall back to the
  ///    plugin's native (MediaStore-aware) delete. Then drop the empty show dir.
  ///  [recycle] moves a plain file to the Windows Recycle Bin instead (dl-2);
  ///  it falls back to a permanent delete when the shell refuses.
  Future<void> _deleteMediaFile(String? fp, {bool recycle = false}) async {
    if (fp == null || fp.isEmpty) return;
    try {
      if (isUriPath(fp)) {
        await _fileDownloader.uri.deleteFile(Uri.parse(fp));
      } else {
        final f = File(fp);
        try {
          if (recycle) {
            await deleteDownloadedFile(f);
          } else if (await f.exists()) {
            await f.delete();
          }
        } catch (_) {}
        if (await f.exists()) {
          try {
            await _fileDownloader.uri.deleteFile(f.uri);
          } catch (_) {}
        }
        // Drop this episode from the show folder's manifest (and remove the
        // manifest itself once no episode is left) so the folder can go.
        if (Platform.isWindows && !await f.exists()) {
          await _folderSync.onFileDeleted(f);
        }
        try {
          final dir = f.parent;
          if (await dir.exists() && await dir.list().isEmpty) {
            await dir.delete();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Size of a finished download, or null to leave what's already recorded.
  ///
  /// Only the background_downloader path reports a size (via
  /// `expectedFileSize`), so HLS — which is fetched in-app and remuxed — always
  /// finished at 0 and the storage total under-counted every anime source.
  /// A content:// URI can't be stat'd, so those keep whatever they had.
  @visibleForTesting
  static Future<int?> sizeOf(String? path) async {
    if (path == null || path.isEmpty || isUriPath(path)) return null;
    try {
      final f = File(path);
      if (!await f.exists()) return null;
      final len = await f.length();
      return len > 0 ? len : null;
    } catch (_) {
      return null;
    }
  }

  /// Finish a download: record its real size, then clear out the file a
  /// previous download of the same episode left behind.
  ///
  /// The record id is source+show+episode with no quality or mirror in it, so
  /// re-downloading an episode at another quality overwrites the record and
  /// used to strand the old file — invisible to the app and a few hundred MB
  /// each. Deleted only once the replacement is safely on disk, so a failed
  /// re-download doesn't cost the copy that already worked.
  Future<void> _markDone(DownloadRecord rec, String? path) async {
    // A retired Windows worker cannot attach its file to a replacement attempt.
    // Preserve its file on handover; the new manager owns recovery/cleanup.
    if (Platform.isWindows &&
        (_disposed ||
            (_records[rec.id] != null &&
                _records[rec.id]!.storageKey != rec.storageKey))) {
      return;
    }
    var latest = _records[rec.id];
    if (latest == null || latest.status == DownloadStatus.canceled) {
      await _deleteMediaFile(path);
      return;
    }
    // Remuxing may remove unwanted audio tracks, so HTTP Content-Length is
    // not the saved file size. Keep native accounting only for unreadable URIs.
    final bytesTotal = await sizeOf(path);
    if (Platform.isWindows &&
        (_disposed ||
            (_records[rec.id] != null &&
                _records[rec.id]!.storageKey != rec.storageKey))) {
      return;
    }
    latest = _records[rec.id];
    if (latest == null || latest.status == DownloadStatus.canceled) {
      await _deleteMediaFile(path);
      return;
    }
    final retained = {
      ...rec.retainedMediaPaths,
      ...latest.retainedMediaPaths,
      if (rec.supersededPath != null) rec.supersededPath!,
      if (latest.supersededPath != null) latest.supersededPath!,
    };
    var done = latest.copyWith(
      status: DownloadStatus.done,
      pendingAudioFinalization: false,
      retryAt: () => null,
      retryHost: () => null,
      retryCount: 0,
      autoResumePending: false,
      error: () => null,
      progress: 1,
      filePath: () => path,
      bytesTotal: bytesTotal,
      supersededPath: () => null,
      retainedMediaPaths: retained
          .where((previous) => previous != path)
          .toList(),
    );
    // Commit the new library path before removing any recoverable old media.
    // Retired paths remain in the committed record across a cleanup interruption.
    try {
      final committed = await _commitCompletedRecord(done);
      if (committed == null) {
        if (!_disposed && _isCanceled(rec.id)) await _deleteMediaFile(path);
        return;
      }
      done = committed;
    } catch (_) {
      if (!_disposed &&
          _records[rec.id]?.status != DownloadStatus.canceled &&
          _records.containsKey(rec.id)) {
        _records[rec.id] = (_records[rec.id] ?? latest).copyWith(
          status: DownloadStatus.failed,
          filePath: () => path,
          retainedMediaPaths: done.retainedMediaPaths,
          error: () =>
              'The file was saved, but the download library could not be updated. Check storage and retry.',
        );
      }
      return;
    }
    if (_disposed) return;
    final current = _records[rec.id];
    if (current == null || current.status == DownloadStatus.canceled) {
      // The awaited save may have crossed a user cancellation/deletion.
      // Reassert that newer intent after the older completion write.
      try {
        if (current == null) {
          await _box.delete(rec.id);
        } else {
          await _box.put(rec.id, current.toMap());
        }
      } catch (_) {}
      await _deleteMediaFile(path);
      return;
    }
    await _publishExternalSubtitles(done);
    _syncFolder(done);
    // Windows: an HLS attempt that moved on to another server or a direct
    // file can leave its partial behind (hundreds of MB). The episode is
    // done now, so those leftovers go. The finished file is never touched.
    if (Platform.isWindows && !done.isTorrent) {
      final hlsOutput = _windowsHlsOutputOrNull(done);
      if (hlsOutput != null) await HlsDownloader.discardPartial(hlsOutput);
    }
    for (final previous in retained) {
      if (previous != path) await _deleteUnreferencedMedia(previous, rec.id);
    }
    // Keep paths whose deletion failed or which another record still owns.
    final remaining = <String>[];
    for (final previous in done.retainedMediaPaths) {
      if (isUriPath(previous) || await File(previous).exists()) {
        remaining.add(previous);
      }
    }
    if (remaining.length != done.retainedMediaPaths.length) {
      final cleaned = done.copyWith(retainedMediaPaths: remaining);
      try {
        await _commitCompletedRecord(cleaned);
      } catch (_) {
        // The verified media/library entry remains valid. Stale retired paths
        // stay recoverable rather than becoming an unhandled background error.
      }
    }
  }

  /// Subtitle downloads finish independently of video. Reconcile their latest
  /// metadata across each awaited save before publishing a completion snapshot.
  /// Newer cancel/delete/pause intent wins every retry of the critical save.
  Future<DownloadRecord?> _commitCompletedRecord(DownloadRecord desired) async {
    while (!_disposed) {
      final before = _records[desired.id];
      if (before == null ||
          before.status == DownloadStatus.canceled ||
          before.status == DownloadStatus.paused) {
        return null;
      }
      desired = desired.copyWith(subtitles: before.subtitles);
      await _persistCompletedRecord(desired);
      if (_disposed) return null;
      final after = _records[desired.id];
      if (after == null ||
          after.status == DownloadStatus.canceled ||
          after.status == DownloadStatus.paused) {
        if (after == null) {
          await _box.delete(desired.id);
        } else {
          await _box.put(desired.id, after.toMap());
        }
        return null;
      }
      if (!listEquals(after.subtitles, desired.subtitles)) continue;
      _records[desired.id] = desired;
      return desired;
    }
    return null;
  }

  /// Critical completion saves are awaited; ordinary progress remains batched.
  Future<void> _persistCompletedRecord(DownloadRecord rec) =>
      _writeCompletedRecord?.call(rec) ?? _box.put(rec.id, rec.toMap());

  /// The record currently held for [rec]'s id when it is still the same
  /// download generation (same storage key), else [rec] itself. A worker
  /// that awaited something writes from this instead of its older snapshot,
  /// so fields set meanwhile (subtitles saved in parallel) are kept.
  DownloadRecord _liveGeneration(DownloadRecord rec) {
    final live = _records[rec.id];
    return live != null && live.storageKey == rec.storageKey ? live : rec;
  }

  /// Subtitles are saved in parallel with the video, so a worker can still
  /// hold a snapshot of the record taken before they were listed (the
  /// direct-file probe in [_enqueueTaskNow], an HLS worker's progress). A
  /// write from such a snapshot of the same generation (same non-empty
  /// storage key) keeps the subtitles already listed instead of dropping
  /// them; a new generation (new storage key) starts without them as before.
  DownloadRecord _keepListedSubtitles(DownloadRecord rec) {
    if (rec.subtitles.isNotEmpty || rec.storageKey.isEmpty) return rec;
    final previous = _records[rec.id];
    if (previous == null ||
        previous.subtitles.isEmpty ||
        previous.storageKey != rec.storageKey) {
      return rec;
    }
    return rec.copyWith(subtitles: previous.subtitles);
  }

  void _put(DownloadRecord rec) {
    rec = _keepListedSubtitles(rec);
    final previous = _records[rec.id];
    _records[rec.id] = rec;
    _box.put(rec.id, rec.toMap());
    // A full save also carries the latest progress (dl-7).
    _unsavedProgress.remove(rec.id);
    _lastProgressSave[rec.id] = progressClock();
    _progressNotifiers[rec.id]?.value = rec.progress;
    if (previous?.status != rec.status) _onStatusChanged(rec);
  }

  /// Bookkeeping when a record changes status: drop stale speed numbers and
  /// tell the Windows close guard / tray that the running count may differ.
  void _onStatusChanged(DownloadRecord rec) {
    if (rec.status != DownloadStatus.downloading) {
      _liveStats.remove(rec.id);
      _rateEstimators.remove(rec.id);
    }
    if (_registeredBackgroundWork) DesktopBackgroundWork.notifyChanged();
  }

  /// Applies a progress tick (dl-7). On Windows progress stays in memory:
  /// the record is saved only when its status (or size) changes or every
  /// [progressSaveIntervalMs], the record's own [progressListenable] updates
  /// on every tick, and the whole manager notifies at most once per
  /// [progressNotifyIntervalMs]. Phone keeps the original save-and-notify.
  ///
  /// [bytesPerSecond] / [timeLeft] come from transports that measure them;
  /// when both are null a rate is estimated from the progress samples (dl-5).
  void _putProgress(
    DownloadRecord rec, {
    double? bytesPerSecond,
    Duration? timeLeft,
  }) {
    if (!Platform.isWindows) {
      _put(rec);
      notifyListeners();
      return;
    }
    final previous = _records[rec.id];
    final now = progressClock();
    final statusChanged = previous?.status != rec.status;
    final shouldSave =
        statusChanged ||
        previous?.bytesTotal != rec.bytesTotal ||
        now - (_lastProgressSave[rec.id] ?? 0) >= progressSaveIntervalMs;
    if (shouldSave) {
      _put(rec);
    } else {
      // Memory only; the next save (or dispose) persists it.
      _records[rec.id] = _keepListedSubtitles(rec);
      _unsavedProgress.add(rec.id);
      _progressNotifiers[rec.id]?.value = rec.progress;
    }
    _updateLiveStats(rec, now, bytesPerSecond, timeLeft);
    if (statusChanged ||
        now - _lastProgressNotify >= progressNotifyIntervalMs) {
      _lastProgressNotify = now;
      notifyListeners();
    }
  }

  /// Records speed / time left for a downloading record (dl-5).
  void _updateLiveStats(
    DownloadRecord rec,
    int now,
    double? bytesPerSecond,
    Duration? timeLeft,
  ) {
    if (rec.status != DownloadStatus.downloading) {
      _liveStats.remove(rec.id);
      _rateEstimators.remove(rec.id);
      return;
    }
    if (bytesPerSecond == null && timeLeft == null) {
      // Fraction-only transports: estimate from the progress samples.
      _liveStats[rec.id] = _rateEstimators
          .putIfAbsent(rec.id, ProgressRateEstimator.new)
          .add(rec.progress, now, bytesTotal: rec.bytesTotal);
      return;
    }
    _liveStats[rec.id] = DownloadLiveStats(
      bytesPerSecond: bytesPerSecond,
      timeLeft: timeLeft,
    );
  }

  /// Writes progress that so far only lived in memory (dl-7).
  void _flushUnsavedProgress() {
    if (_unsavedProgress.isEmpty || !Hive.isBoxOpen(boxName)) return;
    for (final id in _unsavedProgress.toList()) {
      final rec = _records[id];
      if (rec != null) {
        try {
          _box.put(id, rec.toMap());
        } catch (_) {
          // Closing down; the next launch recovers from the last save.
        }
      }
    }
    _unsavedProgress.clear();
  }

  /// All files of a Windows job share its captured root. Legacy native tasks
  /// and completed files already encode an authoritative destination; preserve
  /// it when they predate downloadRoot instead of following today's default.
  String _windowsVideoDirectory(DownloadRecord rec) {
    if (rec.downloadRoot?.isNotEmpty == true) {
      return p.join(rec.downloadRoot!, 'Videos', _safe(rec.showTitle));
    }
    final task = _tasks[rec.id];
    if (task != null && task.baseDirectory == BaseDirectory.root) {
      return task.directory;
    }
    final saved = rec.filePath;
    if (saved != null && saved.isNotEmpty && !isUriPath(saved)) {
      return p.dirname(saved);
    }
    return p.join(_downloadPrefs.locationUri!, 'Videos', _safe(rec.showTitle));
  }

  /// Windows IDs encode the complete tuple without punctuation or boundary
  /// loss. Keep exact legacy records under their original IDs so native resume,
  /// saved paths and offline progress need no migration. Other platforms retain
  /// their existing identity format.
  String _idFor(
    String sourceId,
    String showId,
    String episodeId, {
    String? category,
  }) {
    final legacy = _safe('${sourceId}_${showId}_$episodeId');
    if (!Platform.isWindows) return legacy;
    String key(List<String> tuple) =>
        'download_${sha256.convert(utf8.encode(jsonEncode(tuple)))}';
    final primary = key([sourceId, showId, episodeId]);
    final cut = category == null
        ? null
        : key([sourceId, showId, episodeId, category]);
    // Preserve exact old keys, native task identities and progress. New cuts
    // receive separate identities even when metadata URLs/episode IDs coincide.
    for (final id in [?cut, legacy, primary]) {
      final saved = _records[id];
      if (saved != null &&
          saved.sourceId == sourceId &&
          saved.showId == showId &&
          saved.episodeId == episodeId &&
          (category == null || saved.category == category)) {
        return id;
      }
    }
    if (category != null) return cut!;
    // Compatibility for callers without cut intent; new playback/UI callers
    // pass it explicitly so this fallback cannot silently substitute audio.
    for (final saved in _records.values.toList().reversed) {
      if (saved.sourceId == sourceId &&
          saved.showId == showId &&
          saved.episodeId == episodeId)
        return saved.id;
    }
    return primary;
  }

  static String _safe(String s) =>
      s.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

  /// A readable Windows name plus stable identity for this saved generation.
  /// Preserve old mobile naming and stored paths; native resume uses its saved
  /// task filename. Fractional/missing episode numbers never define identity.
  static String _mediaFileStem(DownloadRecord rec) {
    if (!Platform.isWindows) {
      return '${_safe(rec.showTitle)}_E${rec.episodeNumber?.toInt() ?? ''}_${_safe(rec.quality)}';
    }
    final number = rec.episodeNumber;
    final label = number == null || !number.isFinite
        ? ''
        : number == number.truncateToDouble()
        ? number.toInt().toString()
        : number.toString();
    final season = rec.season == null ? '' : 'S${rec.season}';
    final key = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              rec.sourceId,
              rec.showId,
              rec.episodeId,
              rec.storageKey,
            ]),
          ),
        )
        .toString()
        .substring(0, 32);
    return '${_safe(rec.showTitle)}_${season}E${_safe(label)}_${_safe(rec.quality)}_$key';
  }

  /// File extension (incl. dot) from a url path, defaulting to .mp4.
  static String _ext(String url) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    for (final e in const ['.mp4', '.mkv', '.webm', '.mov', '.m4v']) {
      if (path.endsWith(e)) return e;
    }
    return '.mp4';
  }

  /// Windows: the subtitle tracks a download of [rec] from [source] can save.
  /// See [subtitleOffersFor]; the mirrors are the other links resolved with
  /// [source] for this episode.
  List<Subtitle> _windowsSubtitleOffers(
    DownloadRecord rec,
    VideoSource source,
  ) => subtitleOffersFor(source, _candidates[rec.id] ?? const []);

  /// The subtitle tracks to choose from for a download of [source].
  ///
  /// The tracks [source] itself carries, when it has any. Otherwise the
  /// tracks the other links of the same episode ([mirrors]) carry: some
  /// providers hand subtitles over separately from the links (CloudStream's
  /// subtitle callback, add-on subtitles), so the link a download picked can
  /// arrive without them even though the episode has some. Deduplicated by
  /// address, in the order found.
  @visibleForTesting
  static List<Subtitle> subtitleOffersFor(
    VideoSource source,
    Iterable<VideoSource> mirrors,
  ) {
    if (source.subtitles.isNotEmpty) return source.subtitles;
    final seen = <String>{};
    return [
      for (final mirror in mirrors)
        for (final sub in mirror.subtitles)
          if (sub.url.trim().isNotEmpty && seen.add(sub.url.trim())) sub,
    ];
  }

  /// Subtitle file extension (incl. dot) from the url, then the declared
  /// [format], defaulting to .vtt.
  static String _subExt(String url, String? format) {
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    for (final e in const ['.vtt', '.srt', '.ass', '.ssa', '.sub']) {
      if (path.endsWith(e)) return e;
    }
    final f = (format ?? '').toLowerCase();
    if (f.contains('srt')) return '.srt';
    if (f.contains('ass')) return '.ass';
    if (f.contains('ssa')) return '.ssa';
    return '.vtt';
  }

  /// HLS sources route through the in-app segment downloader; everything else
  /// through background_downloader.
  static bool _isHls(VideoSource s) {
    if (s.container == SourceContainer.hls) return true;
    return (Uri.tryParse(s.url)?.path ?? s.url).toLowerCase().endsWith('.m3u8');
  }

  /// A DASH manifest — a few KB of XML listing where the video lives, not the
  /// video. There is no DASH segment downloader here (HLS has one), so these
  /// can never produce a file.
  ///
  /// Worth spotting BEFORE downloading: without this the manifest is fetched
  /// as if it were the episode, and only the "under 512KB isn't a video" guard
  /// catches it — after a request, a write and a delete, per server, on a
  /// source where every server is DASH.
  static bool isDash(VideoSource s) =>
      (Uri.tryParse(s.url)?.path ?? s.url).toLowerCase().endsWith('.mpd');

  /// Torrent (magnet/.torrent) sources route through the native torrent
  /// download engine — a distinct branch that never touches the HTTP/HLS paths.
  @visibleForTesting
  static bool isTorrentSource(VideoSource s) =>
      s.container == SourceContainer.torrent;

  Future<void> _startTorrentDownload(
    DownloadRecord rec,
    VideoSource source,
  ) async {
    _put(rec.copyWith(isTorrent: true, status: DownloadStatus.downloading));
    notifyListeners();
    try {
      // Torrent save-to-folder is SAF-only; a detected-drive (plain path) choice
      // isn't wired through the native torrent side yet, so fall back to default.
      final loc = _downloadPrefs.locationUri;
      await _torrentSvc.enqueue(
        rec.id,
        source.url,
        saveTreeUri: loc != null && isUriPath(loc) ? loc : null,
        allowMobileData: TorrentPrefs().allowMobileData,
      );
    } catch (e) {
      if (_isCanceled(rec.id)) return;
      final wifi = e is PlatformException && e.code == 'wifi_only';
      AppLogger.instance.log(
        'torrent download start failed (${rec.showTitle}): $e',
        level: 'E',
      );
      _put(
        rec.copyWith(
          status: DownloadStatus.failed,
          error: () => wifi
              ? 'Torrents are set to Wi-Fi only (Settings › Torrents).'
              : 'Torrent download failed to start.',
        ),
      );
      notifyListeners();
    }
  }

  static int _height(VideoSource s) {
    final m = RegExp(r'(\d{3,4})').firstMatch(s.quality ?? '');
    return m == null ? 0 : int.parse(m.group(1)!);
  }

  /// All sources (HLS + direct, both downloadable now) ordered for the requested
  /// quality. 'best' = highest first; otherwise by CLOSENESS to the requested
  /// height (so 360p gets the smallest file) — ties go to the higher quality.
  /// The full ordered list doubles as the try-next fallback.
  static List<VideoSource> _ranked(
    List<VideoSource> sources,
    String quality, {
    required String category,
  }) {
    // Drop what cannot become a file at all, rather than finding out by
    // downloading it.
    final byCategory = sourcesForDownloadCategory(sources, category);
    final list = List<VideoSource>.from(byCategory.where((s) => !isDash(s)));
    if (list.isEmpty) return const [];
    if (quality == 'best') {
      list.sort((a, b) => _height(b).compareTo(_height(a)));
      return list;
    }
    final want = int.tryParse(
      RegExp(r'(\d{3,4})').firstMatch(quality)?.group(1) ?? '',
    );
    if (want == null) {
      list.sort((a, b) => _height(b).compareTo(_height(a)));
      return list;
    }
    list.sort((a, b) {
      final da = (_height(a) - want).abs();
      final db = (_height(b) - want).abs();
      if (da != db) return da.compareTo(db); // closest to requested first
      return _height(b).compareTo(_height(a)); // tie → higher quality
    });
    return list;
  }
}
