import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/player/playback_failover.dart';

/// Windows dead-video-host rules: which mpv errors mean the host can't be
/// reached, when that fails over at once, when resume may be saved, and the
/// audio filter chain without dynaudnorm on Windows.
void main() {
  group('isDesktopHostUnreachableError', () {
    test('the tester log line (tcp connection failed, -138) counts', () {
      expect(
        isDesktopHostUnreachableError(
          'tcp: Connection to tcp://p19-ad-site-sign-sg.tiktokcdn.com:443 '
          'failed: Error number -138 occurred',
        ),
        isTrue,
      );
    });

    test('refused, unreachable, timed out and unresolved hosts count', () {
      for (final line in [
        'tcp: Connection refused',
        'Error number -10061 occurred',
        'Network is unreachable',
        'host unreachable',
        'Connection timed out',
        'Failed to resolve hostname cdn.example.com',
        'Could not resolve host',
      ]) {
        expect(isDesktopHostUnreachableError(line), isTrue, reason: line);
      }
    });

    test('HTTP 403 and 404 on segments count', () {
      for (final line in [
        'HTTP error 403 Forbidden',
        'http: HTTP error 404 Not Found',
        'Server returned 403 Forbidden (access denied)',
        'Server returned 404 Not Found',
      ]) {
        expect(isDesktopHostUnreachableError(line), isTrue, reason: line);
      }
    });

    test('numbers or words inside a link never count', () {
      expect(
        isDesktopHostUnreachableError(
          'Opening https://cdn.example.com/404/timed out/seg-403.ts',
        ),
        isFalse,
      );
    });

    test('unrelated errors do not count', () {
      for (final line in [
        "Option af: 'dynaudnorm' isn't supported.",
        'Failed to recognize file format.',
        'Unsupported codec',
        'Invalid data found when processing input',
        'HTTP error 500 Internal Server Error',
      ]) {
        expect(isDesktopHostUnreachableError(line), isFalse, reason: line);
      }
    });
  });

  group('shouldFailOverDesktopDeadHost', () {
    const hostError =
        'tcp: Connection to tcp://host.example:443 failed: '
        'Error number -138 occurred';

    bool decide({
      bool isWindows = true,
      bool awaitingDecode = true,
      bool isLocalFile = false,
      bool isTorrent = false,
      bool offline = false,
      String error = hostError,
    }) => shouldFailOverDesktopDeadHost(
      isWindows: isWindows,
      awaitingDecode: awaitingDecode,
      isLocalFile: isLocalFile,
      isTorrent: isTorrent,
      offline: offline,
      error: error,
    );

    test('a host error before anything decoded fails over at once', () {
      expect(decide(), isTrue);
    });

    test('never on phone or TV', () {
      expect(decide(isWindows: false), isFalse);
    });

    test('a link that already showed a picture or sound is left alone', () {
      expect(decide(awaitingDecode: false), isFalse);
    });

    test('local files, torrents and offline keep their own paths', () {
      expect(decide(isLocalFile: true), isFalse);
      expect(decide(isTorrent: true), isFalse);
      expect(decide(offline: true), isFalse);
    });

    test('other errors keep the normal recovery (safe second try)', () {
      expect(decide(error: 'Failed to recognize file format.'), isFalse);
    });
  });

  group('shouldSaveDesktopResume', () {
    test('Windows never saves from a link that has not decoded', () {
      expect(
        shouldSaveDesktopResume(isWindows: true, awaitingDecode: true),
        isFalse,
      );
    });

    test('Windows saves once a picture or sound came through', () {
      expect(
        shouldSaveDesktopResume(isWindows: true, awaitingDecode: false),
        isTrue,
      );
    });

    test('phone and TV always save, as before', () {
      expect(
        shouldSaveDesktopResume(isWindows: false, awaitingDecode: true),
        isTrue,
      );
      expect(
        shouldSaveDesktopResume(isWindows: false, awaitingDecode: false),
        isTrue,
      );
    });
  });

  group('mpvAudioFilterChain', () {
    test('Windows never applies dynaudnorm', () {
      expect(mpvAudioFilterChain(normalize: true, isWindows: true), isEmpty);
      expect(mpvAudioFilterChain(normalize: false, isWindows: true), isEmpty);
    });

    test('phone and TV keep dynaudnorm when the setting is on', () {
      expect(
        mpvAudioFilterChain(normalize: true, isWindows: false),
        'dynaudnorm',
      );
      expect(mpvAudioFilterChain(normalize: false, isWindows: false), isEmpty);
    });
  });

  test('the grace after a logged host error is short', () {
    expect(kDesktopDeadHostGrace, lessThan(kDesktopSilentOpenLimit));
    expect(kDesktopDeadHostSlowGrace, lessThan(const Duration(seconds: 30)));
  });

  group('DesktopDeadHostWatch', () {
    const line =
        'tcp: Connection to tcp://p19-ad-site-sign-sg.tiktokcdn.com:443 '
        'failed: Error number -138 occurred';
    final t0 = DateTime(2026, 11, 30, 12);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));

    test('holds resume saving until something decodes', () {
      final w = DesktopDeadHostWatch()..arm(t0);
      expect(w.awaitingDecode, isTrue);
      expect(
        shouldSaveDesktopResume(
          isWindows: true,
          awaitingDecode: w.awaitingDecode,
        ),
        isFalse,
      );
      w.decoded();
      expect(
        shouldSaveDesktopResume(
          isWindows: true,
          awaitingDecode: w.awaitingDecode,
        ),
        isTrue,
      );
    });

    test('a logged host error with no progress gives the link up', () {
      final w = DesktopDeadHostWatch()..arm(t0);
      w.noteLoggedError(line, at(3000));
      expect(w.hasLoggedError, isTrue);
      expect(w.loggedError, line);
      expect(w.loggedErrorIsDead(now: at(4000), cacheSeconds: 0), isFalse);
      expect(w.loggedErrorIsDead(now: at(7000), cacheSeconds: 0), isFalse);
      expect(w.loggedErrorIsDead(now: at(8000), cacheSeconds: 0), isTrue);
    });

    test('a growing cache keeps a slow but healthy link going', () {
      final w = DesktopDeadHostWatch()..arm(t0);
      w.noteLoggedError('Connection timed out', at(3000));
      var cache = 0.0;
      for (var s = 4; s <= 20; s++) {
        cache += 0.05; // stays under kDesktopDeadHostCacheFloor
        expect(
          w.loggedErrorIsDead(now: at(s * 1000), cacheSeconds: cache),
          isFalse,
          reason: 'second $s',
        );
      }
      // Growth stops: the grace starts again from the last growth.
      expect(w.loggedErrorIsDead(now: at(24000), cacheSeconds: cache), isFalse);
      expect(w.loggedErrorIsDead(now: at(25000), cacheSeconds: cache), isTrue);
    });

    test('data already in the cache means the host was reached', () {
      final w = DesktopDeadHostWatch()..arm(t0);
      w.noteLoggedError('HTTP error 404 Not Found', at(3000));
      for (var s = 4; s <= 30; s++) {
        expect(
          w.loggedErrorIsDead(now: at(s * 1000), cacheSeconds: 4.0),
          isFalse,
        );
      }
    });

    test('an unreadable cache waits the longer grace', () {
      final w = DesktopDeadHostWatch()..arm(t0);
      w.noteLoggedError(line, at(3000));
      expect(w.loggedErrorIsDead(now: at(9000)), isFalse);
      expect(w.loggedErrorIsDead(now: at(17000)), isFalse);
      expect(w.loggedErrorIsDead(now: at(18000)), isTrue);
    });

    test('nothing is timed once a picture or sound came through', () {
      final w = DesktopDeadHostWatch()..arm(t0);
      w.noteLoggedError(line, at(3000));
      w.decoded();
      expect(w.hasLoggedError, isFalse);
      expect(w.loggedErrorIsDead(now: at(60000), cacheSeconds: 0), isFalse);
      w.noteLoggedError(line, at(61000));
      expect(w.hasLoggedError, isFalse);
    });

    test('the next mirror on the same host still fails over', () {
      // Sadik's case: both mirrors put their segments on the same host, so
      // the next link logs the exact same line.
      final w = DesktopDeadHostWatch()..arm(t0);
      w.noteLoggedError(line, at(3000));
      expect(w.loggedErrorIsDead(now: at(8000), cacheSeconds: 0), isTrue);
      // Failover opens the next mirror.
      final next = at(9000);
      w.arm(next);
      expect(w.hasLoggedError, isFalse);
      // The old link's line arriving late, inside the settle window: ignored.
      w.noteLoggedError(line, next.add(const Duration(milliseconds: 500)));
      expect(w.hasLoggedError, isFalse);
      expect(
        w.acceptsHostErrorAt(next.add(const Duration(milliseconds: 500))),
        isFalse,
      );
      // The same line from the new link, after the settle window: counted.
      final own = next.add(kDesktopHostErrorSettle);
      expect(w.acceptsHostErrorAt(own), isTrue);
      w.noteLoggedError(line, own);
      expect(w.hasLoggedError, isTrue);
      expect(
        w.loggedErrorIsDead(
          now: own.add(kDesktopDeadHostGrace),
          cacheSeconds: 0,
        ),
        isTrue,
      );
    });

    test('a disarmed watch accepts nothing and holds nothing', () {
      final w = DesktopDeadHostWatch()
        ..arm(t0)
        ..disarm();
      expect(w.awaitingDecode, isFalse);
      expect(w.acceptsHostErrorAt(at(10000)), isFalse);
      w.noteLoggedError(line, at(10000));
      expect(w.hasLoggedError, isFalse);
    });
  });
}
