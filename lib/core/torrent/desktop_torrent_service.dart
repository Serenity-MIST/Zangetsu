import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';
import 'package:flutter/foundation.dart';

import 'torrent_file_pick.dart';
import 'torrent_service.dart';
import 'torrent_stream_server.dart';

/// Why the desktop engine could not start a torrent stream.
class TorrentStreamException implements Exception {
  /// Creates the error with its short machine [code] and a log [message].
  const TorrentStreamException(this.code, [this.message]);

  /// `bad_link`, `no_metadata`, `no_video_in_torrent`, `no_peers`, ...
  final String code;

  /// Extra detail for the log; never shown to the viewer as is.
  final String? message;

  @override
  String toString() =>
      'TorrentStreamException($code${message == null ? '' : ': $message'})';
}

/// Public trackers asked for peers on top of a link's own `tr=` list.
///
/// Stremio addons often hand over a bare info hash; without these the only
/// way to find peers would be the (slow to warm up) DHT.
const List<String> desktopTorrentDefaultTrackers = [
  'udp://tracker.opentrackr.org:1337/announce',
  'udp://open.stealth.si:80/announce',
  'udp://tracker.torrent.eu.org:451/announce',
  'udp://exodus.desync.com:6969/announce',
  'udp://open.demonii.com:1337/announce',
  'udp://tracker.openbittorrent.com:6969/announce',
];

/// The Windows torrent engine: the same [TorrentService] contract the phone
/// uses (`startStream` → a local url, progress [events], `stop`), backed by
/// the pure-Dart `dtorrent_task_v2` client instead of Android's libtorrent.
///
/// One stream at a time. A magnet first fetches the torrent's metadata from
/// peers; a `.torrent` url is downloaded. The chosen video file (the addon's
/// file index, else the largest video) is downloaded in order with its first
/// and last pieces first (MP4 moov / MKV cues), and served to mpv by a
/// loopback [TorrentStreamServer] with range support. `startStream` returns
/// once the first piece is on disk, and throws a [TorrentStreamException]
/// when no metadata or no data arrives in time, so the player can move on
/// to the next source. Everything is kept in a temp folder that is deleted
/// on [stop].
class DesktopTorrentService extends TorrentService {
  /// Creates the engine. The timeouts are parameters only for tests.
  DesktopTorrentService({
    this.metadataTimeout = const Duration(seconds: 45),
    this.stallTimeout = const Duration(seconds: 45),
    this.headTimeout = const Duration(minutes: 3),
    Directory? workRoot,
  }) : _workRoot = workRoot;

  /// Longest wait for a magnet's metadata.
  final Duration metadataTimeout;

  /// Longest time without any new data before the first piece is given up.
  final Duration stallTimeout;

  /// Longest total wait for the first piece, even while data trickles in.
  final Duration headTimeout;

  final Directory? _workRoot;
  final StreamController<TorrentProgress> _events =
      StreamController<TorrentProgress>.broadcast();

  int _generation = 0;
  _ActiveTorrent? _active;
  Future<void>? _stopping;

  @override
  Stream<TorrentProgress> events() => _events.stream;

  @override
  Future<({String id, String localUrl})> startStream(
    String uri, {
    bool allowMobileData = false,
    int? fileIndex,
  }) async {
    final generation = ++_generation;
    await _stopActive();
    bool stale() => generation != _generation;
    if (stale()) throw StateError('torrent request cancelled');

    final active = _ActiveTorrent();
    _active = active;
    var id = '';
    try {
      final source = await _loadModel(uri.trim(), active, stale);
      if (stale()) throw const _Cancelled();
      final model = source.model;
      id = model.infoHash;
      _emit(id, TorrentState.finding);

      final files = [
        for (final f in model.files) (name: f.path, length: f.length),
      ];
      final pick = pickTorrentVideoFile(
        files,
        requestedIndex: fileIndex ?? source.linkFileIndex,
      );
      final file = model.files[pick];

      final dir = await _newWorkDir(id);
      active.workDir = dir;
      final task = TorrentTask.newTask(
        model,
        dir.path,
        true,
        null,
        null,
        const SequentialConfig(
          lookAheadSize: 15,
          adaptiveStrategy: false,
          autoDetectMoovAtom: false,
          enablePeerPriority: false,
        ),
      );
      active.task = task;
      await task.start();
      if (stale()) throw const _Cancelled();
      for (final tracker in {
        ...source.trackers,
        ...desktopTorrentDefaultTrackers.map(Uri.parse),
      }) {
        try {
          task.startAnnounceUrl(tracker, model.infoHashBuffer);
        } catch (_) {}
      }
      for (final peer in source.peers) {
        try {
          task.addPeer(peer, PeerSource.tracker);
        } catch (_) {}
      }

      final bytes = _TaskFileBytes(task, model, file);
      active.bytes = bytes;
      bytes.focusFile();

      await _waitForHead(id, bytes, active, stale);
      if (stale()) throw const _Cancelled();

      final server = await TorrentStreamServer.start(bytes);
      active.server = server;
      if (stale()) throw const _Cancelled();
      _emit(id, TorrentState.ready, peers: task.connectedPeersNumber);
      active.poller = Timer.periodic(const Duration(seconds: 1), (_) {
        if (active.stopped) return;
        _emit(
          id,
          TorrentState.ready,
          bufferPct: bytes.headProgress,
          peers: task.connectedPeersNumber,
          downSpeedBps: (task.currentDownloadSpeed * 1000).round(),
        );
      });
      return (id: id, localUrl: server.url);
    } catch (e) {
      final cancelled = stale() || e is _Cancelled;
      if (!cancelled) {
        debugPrint('[torrent] desktop stream failed: $e');
        _emit(id, TorrentState.error, error: e.toString());
      }
      if (identical(_active, active)) _active = null;
      await _shutDown(active);
      if (cancelled) throw StateError('torrent request cancelled');
      if (e is TorrentStreamException) rethrow;
      if (e is TorrentFilePickError) {
        throw TorrentStreamException(e.code);
      }
      throw TorrentStreamException('engine_error', e.toString());
    }
  }

  @override
  Future<void> stop(String id) {
    ++_generation;
    return _stopActive();
  }

  Future<void> _stopActive() {
    final active = _active;
    _active = null;
    final previous = _stopping;
    if (active == null) return previous ?? Future<void>.value();
    late final Future<void> stopping;
    stopping =
        () async {
          if (previous != null) await previous;
          await _shutDown(active);
        }().whenComplete(() {
          if (identical(_stopping, stopping)) _stopping = null;
        });
    _stopping = stopping;
    return stopping;
  }

  /// Stops everything [active] started and deletes its downloaded data.
  Future<void> _shutDown(_ActiveTorrent active) async {
    if (active.stopped) return;
    active.stopped = true;
    active.poller?.cancel();
    active.bytes?.close();
    final steps = <Future<void> Function()>[
      () async => active.server?.close(),
      () async => active.metadata?.stop(),
      () async => active.task?.stop(),
    ];
    for (final step in steps) {
      try {
        await step().timeout(const Duration(seconds: 10));
      } catch (_) {}
    }
    final dir = active.workDir;
    if (dir != null) {
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } catch (_) {
        // A file still open on Windows; the next start clears the root.
      }
    }
  }

  /// Folder that holds every desktop torrent download.
  Future<Directory> _root() async {
    final root =
        _workRoot ??
        Directory(
          '${Directory.systemTemp.path}${Platform.pathSeparator}'
          'zangetsu_torrents',
        );
    if (!await root.exists()) await root.create(recursive: true);
    return root;
  }

  /// A fresh, empty download folder for torrent [id]; leftovers from earlier
  /// streams are removed first (one stream at a time).
  Future<Directory> _newWorkDir(String id) async {
    final root = await _root();
    try {
      await for (final entry in root.list()) {
        if (entry is Directory && !entry.path.endsWith('metadata')) {
          try {
            await entry.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
    final dir = Directory('${root.path}${Platform.pathSeparator}$id');
    await dir.create(recursive: true);
    return dir;
  }

  /// Turns [uri] into a parsed torrent: a magnet's metadata from peers, or a
  /// `.torrent` file over http(s).
  Future<_TorrentSource> _loadModel(
    String uri,
    _ActiveTorrent active,
    bool Function() stale,
  ) async {
    if (uri.toLowerCase().startsWith('magnet:')) {
      final link = MagnetParser.parse(uri);
      if (link == null) throw const TorrentStreamException('bad_link');
      final hash = link.infoHashString.toLowerCase();
      _emit(hash, TorrentState.finding);
      MetadataDownloader.setCacheDirectory(
        '${(await _root()).path}${Platform.pathSeparator}metadata',
      );
      final trackers = <Uri>[
        ...link.trackers,
        ...desktopTorrentDefaultTrackers.map(Uri.parse),
      ];
      final downloader = MetadataDownloader(hash, trackers: trackers);
      active.metadata = downloader;
      final done = Completer<List<int>>();
      final listener = downloader.createListener();
      listener
        ..on<MetaDataDownloadComplete>((e) {
          if (!done.isCompleted) done.complete(e.data);
        })
        ..on<MetaDataDownloadFailed>((e) {
          if (!done.isCompleted) {
            done.completeError(TorrentStreamException('no_metadata', e.error));
          }
        });
      try {
        await downloader.startDownload();
        final info = await done.future.timeout(
          metadataTimeout,
          onTimeout: () => throw const TorrentStreamException('no_metadata'),
        );
        if (stale()) throw const _Cancelled();
        final peers = <CompactAddress>[
          for (final p in downloader.activePeers) p.address,
        ];
        final model = TorrentParser.parseBytes(wrapInfoDictionary(info));
        return _TorrentSource(
          model,
          trackers: trackers,
          peers: peers,
          linkFileIndex: link.selectedFileIndices?.firstOrNull,
        );
      } finally {
        listener.dispose();
        try {
          await downloader.stop().timeout(const Duration(seconds: 5));
        } catch (_) {}
        active.metadata = null;
      }
    }
    final parsed = Uri.tryParse(uri);
    if (parsed == null ||
        !(parsed.isScheme('http') || parsed.isScheme('https'))) {
      throw const TorrentStreamException('bad_link');
    }
    final bytes = await _download(parsed);
    try {
      final model = TorrentParser.parseBytes(bytes);
      return _TorrentSource(model, trackers: model.announces);
    } catch (e) {
      throw TorrentStreamException('bad_torrent_file', e.toString());
    }
  }

  /// Fetches a `.torrent` file (capped at 8 MB, 20 seconds).
  Future<Uint8List> _download(Uri url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      final request = await client.getUrl(url);
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw TorrentStreamException(
          'bad_torrent_file',
          'HTTP ${response.statusCode}',
        );
      }
      final out = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 20))) {
        out.add(chunk);
        if (out.length > 8 * 1024 * 1024) {
          throw const TorrentStreamException('bad_torrent_file', 'too large');
        }
      }
      return out.takeBytes();
    } on TorrentStreamException {
      rethrow;
    } catch (e) {
      throw TorrentStreamException('bad_torrent_file', e.toString());
    } finally {
      client.close(force: true);
    }
  }

  /// Waits for the file's first piece, sending "finding" / "buffering N%"
  /// while it comes in. Throws `no_peers` when nothing arrives for
  /// [stallTimeout], or the piece is still missing after [headTimeout].
  Future<void> _waitForHead(
    String id,
    _TaskFileBytes bytes,
    _ActiveTorrent active,
    bool Function() stale,
  ) async {
    final started = DateTime.now();
    var lastProgressAt = started;
    var lastProgress = -1.0;
    while (!bytes.headReady) {
      if (stale() || active.stopped) {
        throw const _Cancelled();
      }
      final now = DateTime.now();
      final progress = bytes.headProgress;
      if (progress > lastProgress) {
        lastProgress = progress;
        lastProgressAt = now;
      }
      if (now.difference(lastProgressAt) > stallTimeout ||
          now.difference(started) > headTimeout) {
        throw const TorrentStreamException('no_peers');
      }
      final task = active.task!;
      final peers = task.connectedPeersNumber;
      _emit(
        id,
        peers == 0 && progress == 0
            ? TorrentState.finding
            : TorrentState.buffering,
        bufferPct: progress,
        peers: peers,
        downSpeedBps: (task.currentDownloadSpeed * 1000).round(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  void _emit(
    String id,
    TorrentState state, {
    double bufferPct = 0,
    int peers = 0,
    int downSpeedBps = 0,
    String? error,
  }) {
    if (_events.isClosed) return;
    _events.add(
      TorrentProgress(
        id: id,
        state: state,
        bufferPct: bufferPct,
        peers: peers,
        downSpeedBps: downSpeedBps,
        error: error,
      ),
    );
  }
}

/// Builds a whole `.torrent` from a magnet's downloaded info dictionary
/// ([info] is the bencoded `info` value): `d4:info<info>e`.
@visibleForTesting
Uint8List wrapInfoDictionary(List<int> info) {
  final out = BytesBuilder(copy: false)
    ..add(ascii.encode('d4:info'))
    ..add(info)
    ..add(ascii.encode('e'));
  return out.takeBytes();
}

/// Thrown inside [DesktopTorrentService.startStream] when a newer start or a
/// stop replaced this one; turned into the base contract's [StateError].
class _Cancelled implements Exception {
  const _Cancelled();
}

/// What [DesktopTorrentService] needs to start a task.
class _TorrentSource {
  _TorrentSource(
    this.model, {
    this.trackers = const [],
    this.peers = const [],
    this.linkFileIndex,
  });

  final TorrentModel model;
  final List<Uri> trackers;
  final List<CompactAddress> peers;

  /// The magnet's own `so=` file choice, when the caller gave none.
  final int? linkFileIndex;
}

/// Everything one running stream owns, so a stop can undo it.
class _ActiveTorrent {
  bool stopped = false;
  MetadataDownloader? metadata;
  TorrentTask? task;
  _TaskFileBytes? bytes;
  TorrentStreamServer? server;
  Directory? workDir;
  Timer? poller;
}

/// [TorrentByteSource] over one file of a running [TorrentTask]: a range is
/// ready once every piece under it is verified and on disk.
class _TaskFileBytes implements TorrentByteSource {
  _TaskFileBytes(this._task, this._model, this._file)
    : contentType = torrentVideoContentType(_file.name);

  final TorrentTask _task;
  final TorrentModel _model;
  final TorrentFileModel _file;
  RandomAccessFile? _reader;
  bool _closed = false;

  @override
  final String contentType;

  @override
  int get length => _file.length;

  int get _pieceLength => _model.pieceLength;
  int get _firstPiece => _file.offset ~/ _pieceLength;
  int get _lastPiece =>
      (_file.offset + math.max(_file.length, 1) - 1) ~/ _pieceLength;

  bool _have(int piece) => _task.fileManager?.localHave(piece) ?? false;

  /// Download only this file, in order, with its first and last pieces
  /// first: players read the container index (MP4 moov, MKV cues) at once.
  void focusFile() {
    final selector = _task.pieceManager?.pieceSelector;
    final total = _model.pieces?.length ?? 0;
    final first = _firstPiece;
    final last = _lastPiece;
    if (selector is AdvancedSequentialPieceSelector) {
      selector.setCriticalPieces({
        for (var p = first; p <= math.min(first + 1, last); p++) p,
        for (var p = math.max(first, last - 1); p <= last; p++) p,
      });
      selector.setSkippedPieces([
        for (var p = 0; p < total; p++)
          if (p < first || p > last) p,
      ]);
    }
    // Start the look-ahead window at the file itself (the task begins with
    // every piece of the torrent as its priority list).
    selector?.setPriorityPieces({
      for (var p = first; p <= math.min(first + 15, last); p++) p,
    });
    _task.setPlaybackPosition(_file.offset);
  }

  /// Whether the file's first piece is on disk.
  bool get headReady => _have(_firstPiece);

  /// 0..1 for the first piece: 1 once on disk, else its share of received
  /// blocks (validated pieces only count once written).
  double get headProgress {
    if (headReady) return 1;
    final piece = _task.pieceManager?[_firstPiece];
    if (piece == null || piece.subPiecesCount == 0) return 0;
    final pending = piece.availableSubPieceCount;
    final requested = 1 - pending / piece.subPiecesCount;
    return math.max(piece.completed, requested * 0.95).clamp(0.0, 1.0);
  }

  @override
  Future<void> ensureAvailable(
    int start,
    int endInclusive, {
    required bool Function() isCancelled,
  }) async {
    final from = (_file.offset + start) ~/ _pieceLength;
    final to = (_file.offset + endInclusive) ~/ _pieceLength;
    var moved = false;
    for (var p = from; p <= to; p++) {
      while (!_have(p)) {
        if (_closed) throw StateError('torrent stream stopped');
        if (isCancelled()) return;
        if (!moved) {
          // The player reads here now: download from this spot onwards.
          _task.setPlaybackPosition(_file.offset + start);
          moved = true;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
  }

  @override
  Future<List<int>> read(int offset, int count) async {
    if (_closed) throw StateError('torrent stream stopped');
    final reader = _reader ??= await File(_localPath()).open();
    await reader.setPosition(offset);
    return reader.read(count);
  }

  /// On-disk path of the file, as the download manager laid it out.
  String _localPath() {
    final files = _task.fileManager?.files;
    if (files != null) {
      for (final f in files) {
        if (f.offset == _file.offset && f.length == _file.length) {
          return f.filePath;
        }
      }
    }
    throw StateError('torrent file not found');
  }

  /// Ends every wait and closes the reader.
  void close() {
    _closed = true;
    final reader = _reader;
    _reader = null;
    reader?.close().catchError((Object _) => reader);
  }
}

/// The torrent engine for this app: always [DesktopTorrentService], since
/// this build only runs on Windows (the Android native-channel fallback
/// was removed).
TorrentService createPlatformTorrentService() => DesktopTorrentService();
