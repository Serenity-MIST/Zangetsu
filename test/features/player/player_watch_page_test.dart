import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/player/player_watch_page.dart';

// The portrait phone watch page is gone in the Windows-only app; this file
// keeps the shared loading-screen button check.
void main() {
  testWidgets(
    'shared loading-screen button has compact visuals and a large touch area',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: WatchPlayerButton(
              key: const ValueKey('shared-back'),
              icon: Icons.arrow_back_ios_new_rounded,
              label: 'Back',
              size: 32,
              iconSize: 18,
              onTap: () {},
            ),
          ),
        ),
      );
      final button = find.byKey(const ValueKey('shared-back'));
      expect(tester.getSize(button), const Size(48, 48));
      final circle = find.descendant(
        of: button,
        matching: find.byType(Container),
      );
      expect(tester.getSize(circle), const Size(32, 32));
      expect(
        (tester.widget<Container>(circle).decoration as BoxDecoration).color,
        Colors.black.withValues(alpha: 0.5),
      );
    },
  );
}
