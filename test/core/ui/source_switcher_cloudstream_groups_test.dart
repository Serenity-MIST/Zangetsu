import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/di/injector.dart' show sl;
import 'package:watch_app/core/playback/playback_prefs.dart';
import 'package:watch_app/core/provider/cloudstream_provider.dart';
import 'package:watch_app/core/provider/provider_downloader.dart';
import 'package:watch_app/core/provider/provider_manager.dart';
import 'package:watch_app/core/provider/provider_registry.dart';
import 'package:watch_app/core/provider/provider_repo_registry.dart';
import 'package:watch_app/core/ui/source_switcher.dart';

// Which streaming groups a CloudStream provider lands in. A mixed anime
// provider (anime plus films) also lists under movies on Windows only; phone
// and TV keep the upstream single group.

/// Runtime loader that loads nothing: these tests only read the picker rows.
class _NoopLoader implements ProviderRuntimeLoader {
  @override
  JsProvider? get(String id) => null;
  @override
  Future<void> load({
    required String sourceId,
    required String jsSource,
    String originRepoUrl = '',
    String displayName = '',
  }) async {}
  @override
  void setSettings(String sourceId, Map<String, dynamic> settings) {}
  @override
  void remove(String id) {}
}

/// Fetcher that never touches the network.
class _NoopFetcher implements ProviderJsFetcher {
  @override
  Future<CachedProvider> fetch({
    required String name,
    required String url,
    bool force = false,
  }) async => CachedProvider(
    name: name,
    jsCode: '',
    url: url,
    fetchedAt: DateTime.now(),
  );
  @override
  Future<void> remove(String name) async {}
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('cs_groups_test');
    Hive.init(tempDir.path);
    await ProviderRegistry.init();
    await ProviderReposRegistry.init();
    await PlaybackPrefs.init();
    await CloudStreamManager.init();
    sl.registerSingleton<ProviderRegistry>(
      ProviderRegistry(
        downloader: _NoopFetcher(),
        manager: _NoopLoader(),
        repos: ProviderReposRegistry(dio: Dio()),
      ),
    );
    sl.registerSingleton<PlaybackPrefs>(PlaybackPrefs());
    sl.registerSingleton<CloudStreamManager>(
      CloudStreamManager()..rebuildFromForTest([
        {
          'name': 'Mixed',
          'lang': 'en',
          'types': ['Anime', 'Movie'],
        },
        {
          'name': 'AnimeOnly',
          'lang': 'en',
          'types': ['Anime'],
        },
        {
          'name': 'Films',
          'lang': 'en',
          'types': ['Movie'],
        },
      ]),
    );
    sl.registerSingleton<AniyomiManager>(AniyomiManager());
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await sl.reset();
    await Hive.close();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {}
  });

  /// Labels of the CloudStream rows in one bucket.
  List<String> cs(List<({String id, String label, String? repo, String? icon})> rows) =>
      [for (final r in rows) if (r.label.startsWith('CS · ')) r.label];

  test('phone and TV keep a mixed anime provider in the anime group only', () {
    final b = categorizedSources();
    expect(cs(b.anime), unorderedEquals(['CS · Mixed', 'CS · AnimeOnly']));
    expect(cs(b.movies), ['CS · Films']);
  });

  test('Windows also lists a mixed anime provider under movies', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final b = categorizedSources();
    expect(cs(b.anime), unorderedEquals(['CS · Mixed', 'CS · AnimeOnly']));
    expect(cs(b.movies), unorderedEquals(['CS · Mixed', 'CS · Films']));
  });
}
