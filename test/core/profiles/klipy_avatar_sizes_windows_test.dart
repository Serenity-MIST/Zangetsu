import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/desktop/desktop_prefs.dart';
import 'package:watch_app/core/profiles/klipy_gif_service.dart';

/// Windows KLIPY avatar sharpness for avatars saved with the small 'sm'
/// file: a saved slug is resolved through the KLIPY API (once) and drawn
/// from its larger file, and the larger file found for an 'sm' URL is kept
/// in a local box so it is still known after a restart. The saved URL never
/// changes, and phone/TV never touch the box.
void main() {
  late Directory dir;

  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('klipy_sizes_test');
    Hive.init(dir.path);
    // Open at start-up in the app; the KLIPY box waits for it.
    await Hive.openBox<dynamic>(DesktopPrefs.boxName);
  });

  tearDownAll(() async {
    await Hive.close();
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  setUp(debugClearKlipyLargeAvatarUrls);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// Waits (real time) until the Windows box holds [url] for [key].
  Future<void> waitForSaved(String key, String url) async {
    for (var i = 0; i < 100; i++) {
      if (Hive.isBoxOpen(klipyAvatarSizesBoxName) &&
          Hive.box<dynamic>(klipyAvatarSizesBoxName).get(key) == url) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('$key was not saved');
  }

  test('Windows: a saved slug resolves once and draws the md file', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final adapter = _Adapter();
    final service = KlipyGifService(
      Dio()..httpClientAdapter = adapter,
      baseUrl: 'https://sync.zangetsu.online/klipy/v1',
      accessToken: () => 'test-access-token',
    );

    final stored = await service.avatarUrlForSlug('zoro-wave');
    final again = await service.avatarUrlForSlug('zoro-wave');

    // What a profile keeps is still the small file.
    expect(stored, 'https://static.klipy.com/ii/a1/Small.gif');
    expect(again, stored);
    expect(adapter.requests, 1);
    expect(
      klipyAvatarDisplayUrl(stored!),
      'https://static.klipy.com/ii/b2/Medium.gif',
    );
  });

  test('Windows keeps the larger file across a restart', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    const small = 'https://static.klipy.com/ii/c3/Small.gif';
    const large = 'https://static.klipy.com/ii/d4/Medium.gif';
    rememberKlipyLargeAvatarUrl(small, large);
    await waitForSaved(small, large);

    // A new run: the in-memory lookups are gone, the box is not.
    debugClearKlipyLargeAvatarUrls();
    expect(klipyAvatarDisplayUrl(small), large);
  });

  test('Windows ignores a box entry that is not a KLIPY file', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await ensureKlipyAvatarSizesLoaded();
    const small = 'https://static.klipy.com/ii/e5/Small.gif';
    await Hive.box<dynamic>(
      klipyAvatarSizesBoxName,
    ).put(small, 'https://cdn.example/Medium.gif');
    expect(klipyAvatarDisplayUrl(small), small);
  });

  test('phone neither saves nor draws the larger file', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const small = 'https://static.klipy.com/ii/f6/Small.gif';
    const large = 'https://static.klipy.com/ii/g7/Medium.gif';
    rememberKlipyLargeAvatarUrl(small, large);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(klipyAvatarDisplayUrl(small), small);
    if (Hive.isBoxOpen(klipyAvatarSizesBoxName)) {
      expect(
        Hive.box<dynamic>(klipyAvatarSizesBoxName).containsKey(small),
        isFalse,
      );
    }
  });
}

/// Fake KLIPY proxy: answers `gifs/items` with one GIF whose 'sm' and 'md'
/// files have unrelated paths, like real KLIPY media URLs.
class _Adapter implements HttpClientAdapter {
  /// Number of requests served.
  int requests = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options, _, _) async {
    requests++;
    final body = {
      'result': true,
      'data': {
        'data': [
          {
            'slug': 'zoro-wave',
            'title': 'zoro',
            'file': {
              'xs': {
                'gif': {'url': 'https://static.klipy.com/ii/x0/Tiny.gif'},
              },
              'sm': {
                'gif': {'url': 'https://static.klipy.com/ii/a1/Small.gif'},
              },
              'md': {
                'gif': {'url': 'https://static.klipy.com/ii/b2/Medium.gif'},
              },
            },
          },
        ],
      },
    };
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
