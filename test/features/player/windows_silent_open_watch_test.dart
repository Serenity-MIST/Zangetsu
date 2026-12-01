import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_native.dart';
import 'package:watch_app/features/player/playback_failover.dart';

const _step = Duration(seconds: 1);

/// One look at mpv for the watch, with healthy-looking defaults overridden
/// per test.
DesktopAvSample _look({
  bool opened = true,
  bool? videoOut = false,
  bool audioOut = false,
  bool playing = true,
  bool buffering = false,
  Duration position = Duration.zero,
}) => DesktopAvSample(
  opened: opened,
  videoOut: videoOut,
  audioOut: audioOut,
  playing: playing,
  buffering: buffering,
  position: position,
);

/// Feeds [count] identical looks and returns the last verdict.
DesktopSilentVerdict _feed(
  DesktopSilentOpenWatch watch,
  int count,
  DesktopAvSample Function(int i) look,
) {
  var v = DesktopSilentVerdict.keepWatching;
  for (var i = 0; i < count; i++) {
    v = watch.add(look(i), _step);
  }
  return v;
}

void main() {
  group('Windows no-picture-no-sound watch', () {
    test('black and silent while playing for the limit is dead', () {
      final watch = DesktopSilentOpenWatch();
      final seconds = kDesktopSilentOpenLimit.inSeconds;
      expect(
        _feed(watch, seconds - 1, (_) => _look()),
        DesktopSilentVerdict.keepWatching,
      );
      expect(watch.add(_look(), _step), DesktopSilentVerdict.dead);
      expect(watch.positionMoved, isFalse);
    });

    test('subtitles running on black (clock moving) is still dead', () {
      final watch = DesktopSilentOpenWatch(limit: const Duration(seconds: 5));
      final v = _feed(watch, 5, (i) => _look(position: Duration(seconds: i)));
      expect(v, DesktopSilentVerdict.dead);
      expect(watch.positionMoved, isTrue);
    });

    test('a picture at any point is healthy and stays healthy', () {
      final watch = DesktopSilentOpenWatch(limit: const Duration(seconds: 3));
      _feed(watch, 2, (_) => _look());
      expect(watch.add(_look(videoOut: true), _step), isHealthy);
      expect(_feed(watch, 10, (_) => _look()), isHealthy);
    });

    test('sound alone is healthy', () {
      final watch = DesktopSilentOpenWatch();
      expect(watch.add(_look(audioOut: true), _step), isHealthy);
    });

    test('buffering time never counts', () {
      final watch = DesktopSilentOpenWatch(limit: const Duration(seconds: 3));
      expect(
        _feed(watch, 60, (_) => _look(buffering: true)),
        DesktopSilentVerdict.keepWatching,
      );
      expect(watch.silentFor, Duration.zero);
    });

    test('slow buffering between silent looks does not add up early', () {
      final watch = DesktopSilentOpenWatch(limit: const Duration(seconds: 4));
      // Two silent seconds, long buffering, one silent second: 3 < 4.
      _feed(watch, 2, (_) => _look());
      _feed(watch, 30, (_) => _look(buffering: true));
      expect(watch.add(_look(), _step), DesktopSilentVerdict.keepWatching);
      expect(watch.add(_look(), _step), DesktopSilentVerdict.dead);
    });

    test('paused, not yet opened or unreadable looks never count', () {
      final watch = DesktopSilentOpenWatch(limit: const Duration(seconds: 2));
      _feed(watch, 10, (_) => _look(playing: false));
      _feed(watch, 10, (_) => _look(opened: false));
      _feed(watch, 10, (_) => _look(videoOut: null));
      expect(watch.silentFor, Duration.zero);
    });

    test('the dead verdict does not change afterwards', () {
      final watch = DesktopSilentOpenWatch(limit: const Duration(seconds: 1));
      expect(watch.add(_look(), _step), DesktopSilentVerdict.dead);
      expect(
        watch.add(_look(videoOut: true), _step),
        DesktopSilentVerdict.dead,
      );
    });
  });

  group('silent link log line', () {
    test('names type, headers, decoder and mpv errors, never values', () {
      final line = describeSilentLink(
        why: 'no video or audio for 20s after open',
        streamType: 'hls',
        headerNames: const ['Referer', 'User-Agent'],
        decoderPref: 'auto',
        hwdecCurrent: 'd3d11va',
        videoCodec: 'h264',
        audioCodec: null,
        vid: '1',
        aid: 'no',
        positionMoved: true,
        mpvErrors: const ['ffmpeg: HTTP error 403 Forbidden'],
      );
      expect(line, contains('type=hls'));
      expect(line, contains('headers=Referer,User-Agent'));
      expect(line, contains('decoder=auto hwdec=d3d11va'));
      expect(line, contains('acodec=-'));
      expect(line, contains('aid=no'));
      expect(line, contains('clock=moving'));
      expect(line, contains('HTTP error 403'));
    });

    test('no headers and no errors read as none', () {
      final line = describeSilentLink(
        why: 'x',
        streamType: 'mp4',
        headerNames: const [],
        decoderPref: 'sw',
        positionMoved: false,
        mpvErrors: const [],
      );
      expect(line, contains('headers=none'));
      expect(line, contains('mpv errors: none'));
      expect(line, contains('clock=stuck'));
    });
  });

  group('monitor-change video refresh', () {
    test('the nudge size is two pixels larger each way', () {
      expect(monitorRefreshNudgeSize((1920, 1080)), (1922, 1082));
    });

    test('seeks in place only while frames keep dropping during play', () {
      expect(
        shouldSeekAfterMonitorRefresh(
          dropsBefore: 10,
          dropsAfter: 10 + kMonitorRefreshDropSlack + 1,
          playing: true,
          buffering: false,
        ),
        isTrue,
      );
      expect(
        shouldSeekAfterMonitorRefresh(
          dropsBefore: 10,
          dropsAfter: 10 + kMonitorRefreshDropSlack,
          playing: true,
          buffering: false,
        ),
        isFalse,
      );
      expect(
        shouldSeekAfterMonitorRefresh(
          dropsBefore: 0,
          dropsAfter: 500,
          playing: false,
          buffering: false,
        ),
        isFalse,
      );
      expect(
        shouldSeekAfterMonitorRefresh(
          dropsBefore: 0,
          dropsAfter: 500,
          playing: true,
          buffering: true,
        ),
        isFalse,
      );
      expect(
        shouldSeekAfterMonitorRefresh(
          dropsBefore: null,
          dropsAfter: 500,
          playing: true,
          buffering: false,
        ),
        isFalse,
      );
    });

    test('the runner event reaches displayChanges', () async {
      final got = expectLater(DesktopNative.displayChanges, emits(null));
      await DesktopNative.debugHandleNativeCall(
        const MethodCall('displayChanged'),
      );
      await got;
    });
  });
}

/// Matches [DesktopSilentVerdict.healthy].
const Matcher isHealthy = _IsHealthy();

/// Matcher for the healthy verdict (reads better in the tests above).
class _IsHealthy extends Matcher {
  /// Builds the matcher.
  const _IsHealthy();

  @override
  bool matches(Object? item, Map<dynamic, dynamic> matchState) =>
      item == DesktopSilentVerdict.healthy;

  @override
  Description describe(Description description) =>
      description.add('DesktopSilentVerdict.healthy');
}
