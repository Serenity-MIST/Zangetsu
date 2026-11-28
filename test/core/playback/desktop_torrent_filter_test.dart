import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/models/video_source.dart';
import 'package:watch_app/core/playback/desktop_torrent_filter.dart';
import 'package:watch_app/features/player/playback_failover.dart';

const _magnet = VideoSource(url: 'magnet:?xt=urn:btih:abc', quality: '1080p');
const _file = VideoSource(url: 'https://x.test/show.torrent', quality: '1080p');
const _tagged = VideoSource(
  url: 'https://x.test/stream',
  container: SourceContainer.torrent,
);
const _direct = VideoSource(url: 'https://x.test/a.m3u8', quality: '720p');

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  group('Windows', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);

    test('torrent and magnet links are unplayable', () {
      expect(desktopTorrentsUnplayable, isTrue);
      expect(isDesktopUnplayableTorrent(_magnet), isTrue);
      expect(isDesktopUnplayableTorrent(_file), isTrue);
      expect(isDesktopUnplayableTorrent(_tagged), isTrue);
      expect(isDesktopUnplayableTorrent(_direct), isFalse);
    });

    test('they are left out of a list, and a torrent-only list empties', () {
      expect(withoutDesktopTorrents([_magnet, _direct, _file]), [_direct]);
      expect(withoutDesktopTorrents([_magnet, _file]), isEmpty);
    });

    test('failover never picks a torrent as the next server', () {
      final failed = const VideoSource(url: 'https://x.test/dead.m3u8');
      expect(
        pickPlaybackFallback(
          failed: failed,
          sources: [failed, _magnet, _direct],
          triedUrls: {failed.url},
          preferredQuality: 'auto',
        ),
        _direct,
      );
      expect(
        pickPlaybackFallback(
          failed: failed,
          sources: [failed, _magnet],
          triedUrls: {failed.url},
          preferredQuality: 'auto',
        ),
        isNull,
      );
    });
  });

  group('Android (unchanged)', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

    test('torrents stay in the list', () {
      expect(desktopTorrentsUnplayable, isFalse);
      expect(isDesktopUnplayableTorrent(_magnet), isFalse);
      final all = [_magnet, _direct];
      expect(identical(withoutDesktopTorrents(all), all), isTrue);
    });

    test('failover may still pick a torrent', () {
      final failed = const VideoSource(url: 'https://x.test/dead.m3u8');
      expect(
        pickPlaybackFallback(
          failed: failed,
          sources: [failed, _magnet],
          triedUrls: {failed.url},
          preferredQuality: 'auto',
        ),
        _magnet,
      );
    });
  });
}
