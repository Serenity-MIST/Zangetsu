import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/models/episode.dart';
import 'package:watch_app/core/playback/playback_prefs.dart';
import 'package:watch_app/core/playback/resume_store.dart';
import 'package:watch_app/core/playback/title_prefs.dart';
import 'package:watch_app/features/player/tv_native_player.dart';

class _UnusedResumeStore implements ResumeStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('zangetsu/tv_player');
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tv-subtitle-test');
    Hive.init(directory.path);
    await PlaybackPrefs.init();
    await TitlePrefsStore.init();
    sl.registerSingleton<PlaybackPrefs>(PlaybackPrefs());
    sl.registerSingleton<TitlePrefsStore>(TitlePrefsStore());
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await sl.reset();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  /// Plays [show] and returns the subtitle choice the TV player was given.
  /// [pick] is chosen by the viewer while it is on screen.
  Future<Object?> play(String show, {String? pick}) async {
    Object? sent;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'launch') return null;
      sent = (call.arguments as Map)['subtitlePreference'];
      if (pick != null) {
        await TvNativePlayer.debugHandleNativeCall(
          MethodCall('rememberSubtitle', {'choice': pick}),
        );
      }
      return {'launched': true};
    });
    await TvNativePlayer.play(
      sourceId: 'test',
      showUrl: show,
      episodes: const [Episode(id: '1', title: 'Episode 1', url: 'ep1')],
      startIndex: 0,
      resume: _UnusedResumeStore(),
      resolveSources: (_) async => const [],
    );
    return sent;
  }

  test('the global subtitle setting reaches the TV player', () async {
    expect(await play('show-a'), '');
    await sl<PlaybackPrefs>().setSubtitlePreference('en');
    expect(await play('show-a'), 'en');
  });

  test('a pick made while watching is kept for that show only', () async {
    await sl<PlaybackPrefs>().setSubtitlePreference('en');
    await play('show-a', pick: 'off');
    expect(await play('show-a'), 'off');
    expect(await play('show-b'), 'en');
  });
}
