import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/playback/tv_track_helpers.dart';

void main() {
  group('tvEpisodeUrl', () {
    test('rewrites sub<->dub', () {
      expect(tvEpisodeUrl('https://x/anime/sub/1', 'dub'), 'https://x/anime/dub/1');
      expect(tvEpisodeUrl('https://x/anime/dub/1', 'sub'), 'https://x/anime/sub/1');
    });
    test('no marker is a no-op', () {
      expect(tvEpisodeUrl('https://x/anime/ep1', 'dub'), 'https://x/anime/ep1');
    });
  });

  group('episodeUrlAfterCategorySwitch', () {
    // Regression: TV Audio menu Sub/Dub. Opaque episode urls (AniKoto etc.)
    // don't rewrite — without the other cut's list, picking Sub while on Dub
    // keeps resolving the Dub episode (wrong audio + stale checkmark race).
    test('opaque url without other list stays on the wrong cut', () {
      expect(categorySwitchNeedsEpisodeRefetch('https://anikoto/data/DUB', 'sub'), isTrue);
      expect(
        episodeUrlAfterCategorySwitch(
          currentUrl: 'https://anikoto/data/DUB',
          category: 'sub',
          index: 0,
        ),
        'https://anikoto/data/DUB',
      );
    });
    test('opaque url with other list swaps to that cut', () {
      expect(
        episodeUrlAfterCategorySwitch(
          currentUrl: 'https://anikoto/data/DUB',
          category: 'sub',
          index: 0,
          otherCategoryUrls: const ['https://anikoto/data/SUB'],
        ),
        'https://anikoto/data/SUB',
      );
    });
    test('rewriteable url does not need the other list', () {
      expect(categorySwitchNeedsEpisodeRefetch('https://x/anime/dub/1', 'sub'), isFalse);
      expect(
        episodeUrlAfterCategorySwitch(
          currentUrl: 'https://x/anime/dub/1',
          category: 'sub',
          index: 0,
          otherCategoryUrls: const ['https://ignored'],
        ),
        'https://x/anime/sub/1',
      );
    });
  });

  group('subtitleMime', () {
    test('by format', () {
      expect(subtitleMime('vtt'), 'text/vtt');
      expect(subtitleMime('ass'), 'text/x-ssa');
      expect(subtitleMime('srt'), 'application/x-subrip');
    });
    test('sniffs url when format missing', () {
      expect(subtitleMime(null, url: 'https://x/a.vtt'), 'text/vtt');
      expect(subtitleMime('', url: 'https://x/a.srt?y=1'), 'application/x-subrip');
    });
  });

  group('qualityHeight', () {
    test('parses labels', () {
      expect(qualityHeight('1080p'), 1080);
      expect(qualityHeight('720p'), 720);
      expect(qualityHeight('4K'), 2160);
      expect(qualityHeight('2160p'), 2160);
      expect(qualityHeight('auto'), 0);
    });
  });

  group('subtitleFontAsset', () {
    test('maps known families, null otherwise', () {
      expect(subtitleFontAsset('Inter'), 'assets/fonts/Inter.ttf');
      expect(subtitleFontAsset('Noto Sans'), 'assets/fonts/NotoSans-Regular.ttf');
      expect(subtitleFontAsset('Poppins'), isNull); // download-on-demand
      expect(subtitleFontAsset(''), isNull);
      expect(subtitleFontAsset('Comic Sans'), isNull);
    });
  });

  group('subtitleFontFileName', () {
    test('maps family to ttf filename', () {
      expect(subtitleFontFileName('Inter'), 'Inter.ttf');
      expect(subtitleFontFileName('Poppins'), 'Poppins-Regular.ttf');
      expect(subtitleFontFileName(''), isNull);
    });
  });

  group('parseSubtitleColor', () {
    test('RRGGBBAA -> ARGB', () {
      expect(parseSubtitleColor('#FFFFFFFF'), 0xFFFFFFFF);
      expect(parseSubtitleColor('FF0000FF'), 0xFFFF0000); // red, opaque
    });
    test('RRGGBB gets opaque alpha', () {
      expect(parseSubtitleColor('#00FF00'), 0xFF00FF00);
    });
    test('garbage -> opaque white', () {
      expect(parseSubtitleColor('nope'), 0xFFFFFFFF);
    });
  });
}
