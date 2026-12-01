import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/aniyomi/aniyomi_repo.dart';
import 'package:watch_app/core/mihon/mihon_extension_service.dart';

/// Builds a minimal repo entry with the given [apkUrl] and [jarUrl].
AniyomiRepoEntry _entry(String apkUrl, {String jarUrl = ''}) =>
    AniyomiRepoEntry(
      name: 'X',
      pkg: 'eu.kanade.tachiyomi.extension.en.x',
      apk: 'x.apk',
      lang: 'en',
      version: '1.6.1',
      code: 1,
      nsfw: false,
      sources: const [],
      repoBaseUrl: 'https://repo.test',
      absoluteApkUrl: apkUrl,
      jarUrl: jarUrl,
    );

void main() {
  test('uses the index jarUrl when present', () {
    expect(
      MihonExtensionService.jarUrlFor(
          _entry('https://a.test/x.apk', jarUrl: 'https://b.test/y.jar')),
      'https://b.test/y.jar',
    );
  });

  test('derives the jar next to the apk when the index has none', () {
    expect(
      MihonExtensionService.jarUrlFor(
          _entry('https://github.com/o/r/releases/download/v1/x.apk?raw=1')),
      'https://github.com/o/r/releases/download/v1/x.jar',
    );
  });

  test('returns null for non-https or non-apk urls', () {
    expect(MihonExtensionService.jarUrlFor(_entry('http://a.test/x.apk')),
        isNull);
    expect(MihonExtensionService.jarUrlFor(_entry('https://a.test/x.zip')),
        isNull);
  });
}
