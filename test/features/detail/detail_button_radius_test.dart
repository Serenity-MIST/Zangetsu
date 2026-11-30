import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/detail/detail_screen.dart';
import 'package:watch_app/features/detail/wrong_title_sheet.dart';

/// Corner radii of the show page's Play / Download buttons and the Auto
/// Resolve source row: rounder (full pills) on Windows, unchanged on phone
/// and TV.
void main() {
  group('detailHeroButtonRadius', () {
    test('Windows Play and Download are full 40px pills', () {
      expect(kDesktopHeroButtonRadius, 20);
      expect(detailHeroButtonRadius(windows: true), kDesktopHeroButtonRadius);
    });

    test('phone pill Play keeps its 26 radius', () {
      expect(detailHeroButtonRadius(pill: true, windows: false), 26);
    });

    test('TV and phone labelled buttons keep the 8px corners', () {
      expect(detailHeroButtonRadius(windows: false), 8);
    });
  });

  group('matchLinePillRadius', () {
    test('compact (Windows) row matches the Windows buttons', () {
      expect(matchLinePillRadius(compact: true), kDesktopHeroButtonRadius);
    });

    test('phone row keeps its 26 radius', () {
      expect(matchLinePillRadius(compact: false), 26);
    });
  });
}
