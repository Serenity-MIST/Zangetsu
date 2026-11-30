import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/core/torrent/desktop_torrent_playback.dart';
import 'package:watch_app/core/torrent/torrent_service.dart';
import 'package:watch_app/features/player/playback_failover.dart';

/// A [TorrentService] that records the call and answers without a swarm.
class _FakeTorrentService extends TorrentService {
  /// Creates the fake; [fail] makes [startStream] throw instead.
  _FakeTorrentService({this.fail = false});

  /// Whether [startStream] throws.
  final bool fail;

  /// The arguments of the last [startStream] call.
  String? uri;
  bool? allowMobileData;
  int? fileIndex;

  @override
  Future<({String id, String localUrl})> startStream(
    String uri, {
    bool allowMobileData = false,
    int? fileIndex,
  }) async {
    this.uri = uri;
    this.allowMobileData = allowMobileData;
    this.fileIndex = fileIndex;
    if (fail) throw StateError('no peers');
    return (id: 't1', localUrl: 'http://127.0.0.1:5000/t1/0');
  }
}

void main() {
  const magnet = VideoSource(
    url: 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
    quality: '1080p',
    label: 'Torrentio 1080p',
    container: SourceContainer.torrent,
    torrentFileIndex: 2,
  );
  const direct = VideoSource(url: 'https://cdn.example/ep1.m3u8');

  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('a torrent plays the engine local url as an mp4 file', () async {
    final service = _FakeTorrentService();
    final t = await startTorrentPlayback(
      service,
      magnet,
      allowMobileData: true,
    );
    expect(service.uri, magnet.url);
    expect(service.allowMobileData, isTrue);
    expect(service.fileIndex, 2);
    expect(t.id, 't1');
    expect(t.source.url, 'http://127.0.0.1:5000/t1/0');
    expect(t.source.container, SourceContainer.mp4);
    expect(t.source.quality, '1080p');
    expect(t.source.label, 'Torrentio 1080p');
  });

  test('a failing engine throws so the player can fall back', () {
    expect(
      startTorrentPlayback(
        _FakeTorrentService(fail: true),
        magnet,
        allowMobileData: false,
      ),
      throwsStateError,
    );
  });

  test('a hand pick says it failed, an automatic pick moves on', () {
    expect(
      desktopTorrentFallback(byHand: true),
      DesktopTorrentFallback.showMessage,
    );
    expect(
      desktopTorrentFallback(byHand: false),
      DesktopTorrentFallback.nextSource,
    );
  });

  test('a torrent with no first frame is left after the start window', () {
    expect(kDesktopTorrentStartWindow, const Duration(seconds: 75));
    expect(
      shouldLeaveDesktopTorrent(engineOn: true, watching: true, started: false),
      isTrue,
    );
  });

  test('a torrent already playing is never left', () {
    expect(
      shouldLeaveDesktopTorrent(engineOn: true, watching: true, started: true),
      isFalse,
    );
    expect(
      shouldLeaveDesktopTorrent(
        engineOn: true,
        watching: true,
        started: true,
        error: 'Failed to open',
        sinceOpen: const Duration(seconds: 10),
      ),
      isFalse,
    );
  });

  test('a fatal mpv error before the first frame leaves the torrent', () {
    expect(
      shouldLeaveDesktopTorrent(
        engineOn: true,
        watching: true,
        started: false,
        error: 'Failed to open http://127.0.0.1:5000/t1/0',
        sinceOpen: const Duration(seconds: 5),
      ),
      isTrue,
    );
    // Harmless errors, and errors in the settle window, do not.
    expect(
      shouldLeaveDesktopTorrent(
        engineOn: true,
        watching: true,
        started: false,
        error: 'subtitle',
        harmless: true,
        sinceOpen: const Duration(seconds: 5),
      ),
      isFalse,
    );
    expect(
      shouldLeaveDesktopTorrent(
        engineOn: true,
        watching: true,
        started: false,
        error: 'Failed to open',
        sinceOpen: const Duration(milliseconds: 500),
      ),
      isFalse,
    );
  });

  test('off Windows: nothing is ever left', () {
    expect(
      shouldLeaveDesktopTorrent(
        engineOn: false,
        watching: true,
        started: false,
      ),
      isFalse,
    );
    expect(
      shouldLeaveDesktopTorrent(
        engineOn: true,
        watching: false,
        started: false,
      ),
      isFalse,
    );
  });

  test('Windows: torrents always go to the desktop engine', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(desktopTorrentEngineOn, isTrue);
    expect(isDesktopEngineTorrent(magnet), isTrue);
    expect(isDesktopEngineTorrent(direct), isFalse);
  });

  test('Windows: failover may pick a torrent as the next link', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final failed = const VideoSource(url: 'https://x.test/dead.m3u8');
    expect(
      pickPlaybackFallback(
        failed: failed,
        sources: [failed, magnet],
        triedUrls: {failed.url},
        preferredQuality: 'auto',
      ),
      magnet,
    );
  });

  test('phone and TV never use the desktop engine', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(desktopTorrentEngineOn, isFalse);
    expect(isDesktopEngineTorrent(magnet), isFalse);
  });
}
