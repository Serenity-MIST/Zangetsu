import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:watch_app/core/mangayomi/mangayomi_source_id.dart';
import 'package:watch_app/core/mode/content_mode.dart';
import 'package:zangetsu_source_bridge/zangetsu_source_bridge.dart';

void main() {
  test(
    'reads the declared Mangayomi content type from a stable source key',
    () {
      expect(
        mangayomiContentTypeOf('mg:repo:0:0:17'),
        MangayomiContentType.manga,
      );
      expect(
        mangayomiContentTypeOf('mg:repo:1:1:23'),
        MangayomiContentType.video,
      );
      expect(
        mangayomiContentTypeOf('mg:repo:1:1:-228451656'),
        MangayomiContentType.video,
      );
      expect(
        mangayomiContentTypeOf('mg:repo:2:0:31'),
        MangayomiContentType.novel,
      );
    },
  );

  test('does not classify unrelated or malformed source ids', () {
    expect(mangayomiContentTypeOf('mihon:17'), isNull);
    expect(mangayomiContentTypeOf('mg:repo:9:0:17'), isNull);
    expect(mangayomiContentTypeOf('mg:repo:0'), isNull);
  });

  test('matches each source only to its declared content mode', () {
    expect(
      sourceIdMatchesContentMode('mg:repo:0:0:17', ContentMode.manga),
      isTrue,
    );
    expect(
      sourceIdMatchesContentMode('mg:repo:0:0:17', ContentMode.anime),
      isFalse,
    );
    expect(
      sourceIdMatchesContentMode('mg:repo:1:1:23', ContentMode.anime),
      isTrue,
    );
    expect(
      sourceIdMatchesContentMode('mg:repo:2:0:31', ContentMode.novel),
      isTrue,
    );
    expect(sourceIdMatchesContentMode('mihon:17', ContentMode.manga), isTrue);
    expect(sourceIdMatchesContentMode('lnr:17', ContentMode.novel), isTrue);
    expect(sourceIdMatchesContentMode('legacy-js', ContentMode.anime), isTrue);
  });
  test('malformed Mangayomi keys never fall back to legacy streaming on '
      'Windows', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      for (final key in ['mg:repo:9:0:17', 'mg:repo:0', 'mg::0:0:1']) {
        for (final mode in ContentMode.values) {
          expect(sourceIdMatchesContentMode(key, mode), isFalse);
        }
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
