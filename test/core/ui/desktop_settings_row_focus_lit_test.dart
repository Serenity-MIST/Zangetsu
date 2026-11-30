import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/ui/desktop_hover.dart';
import 'package:watch_app/core/ui/desktop_settings_surface.dart';

/// Repro for the Providers hub "two rows lit" report: checks which non-hover
/// "lit" states (keyboard focus, click focus, route return) can keep a
/// GraphiteSettingsControl lit while the mouse is on another row, and how
/// far the 1.008 hover scale pushes the row towards the panel border.
void main() {
  const titles = ['CloudStream', 'Aniyomi'];

  Finder rowOf(String t) => find.ancestor(
    of: find.text(t),
    matching: find.byType(GraphiteSettingsControl),
  );

  /// Fill alpha and border alpha of the row's AnimatedContainer decoration.
  (double, double) litOf(WidgetTester tester, String t) {
    final c = tester.widget<Container>(
      find
          .descendant(
            of: find.descendant(of: rowOf(t), matching: find.byType(AnimatedContainer)),
            matching: find.byType(Container),
          )
          .first,
    );
    final d = c.decoration! as BoxDecoration;
    final b = d.border! as Border;
    return (d.color?.a ?? 0, b.top.color.a);
  }

  Widget hub(GlobalKey<NavigatorState> nav) => MaterialApp(
    navigatorKey: nav,
    theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
    home: Scaffold(
      body: DesktopSettingsScope(
        child: ListView(
          padding: EdgeInsets.zero,
          children: [
            for (final t in titles) ...[
              GraphiteSettingsPanel(
                margin: EdgeInsets.zero,
                children: [
                  GraphiteSettingsControl(
                    icon: Icons.extension_rounded,
                    title: t,
                    subtitle: 'Extensions',
                    onTap: () => nav.currentState!.push(
                      MaterialPageRoute<void>(
                        builder: (_) => const Scaffold(body: Text('sub')),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          ],
        ),
      ),
    ),
  );

  testWidgets('focus / click / return: which row stays lit', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(hub(nav));
      await tester.pumpAndSettle();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(600, 700));
      addTearDown(mouse.removePointer);

      final a = tester.getCenter(rowOf('CloudStream'));
      final b = tester.getCenter(rowOf('Aniyomi'));

      // 1) Mouse click on row A, back, then hover B.
      await mouse.moveTo(a);
      await tester.pumpAndSettle();
      await mouse.down(a);
      await mouse.up();
      await tester.pumpAndSettle();
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      await mouse.moveTo(b);
      await tester.pumpAndSettle();
      debugPrint(
        'CLICK+BACK: primaryFocus=${FocusManager.instance.primaryFocus} '
        'A=${litOf(tester, 'CloudStream')} B=${litOf(tester, 'Aniyomi')}',
      );
      final clickA = litOf(tester, 'CloudStream');

      // 2) Keyboard focus on row A (Tab), then hover B.
      await mouse.moveTo(const Offset(600, 700));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      // Keyboard focus alone still shows: fill plus the accent edge.
      final keyA = litOf(tester, 'CloudStream');
      await mouse.moveTo(b);
      await tester.pumpAndSettle();
      final tabA = litOf(tester, 'CloudStream');
      debugPrint(
        'TAB+HOVER: primaryFocus=${FocusManager.instance.primaryFocus} '
        'A=$tabA B=${litOf(tester, 'Aniyomi')}',
      );

      // 3) After Tab, click row B with the mouse: does focus leave A?
      await mouse.down(b);
      await mouse.up();
      await tester.pumpAndSettle();
      nav.currentState!.pop();
      await tester.pumpAndSettle();
      await mouse.moveTo(const Offset(600, 700));
      await tester.pumpAndSettle();
      final returnA = litOf(tester, 'CloudStream');
      final returnB = litOf(tester, 'Aniyomi');
      debugPrint(
        'TAB, CLICK B, BACK, MOUSE OUT: primaryFocus='
        '${FocusManager.instance.primaryFocus} '
        'A=${litOf(tester, 'CloudStream')} B=${litOf(tester, 'Aniyomi')}',
      );

      // 4) Geometry of the 1.008 hover scale against the panel edge.
      await mouse.moveTo(b);
      await tester.pumpAndSettle();
      final panel = tester.getRect(
        find.ancestor(of: rowOf('Aniyomi'), matching: find.byType(GraphiteSettingsPanel)),
      );
      final row = tester.getRect(
        find.descendant(of: rowOf('Aniyomi'), matching: find.byType(AnimatedContainer)),
      );
      final scaledW = row.width * 1.008;
      final scaledH = row.height * 1.008;
      debugPrint(
        'GEOMETRY: panel=$panel rowBox=$row '
        'unscaledGapX=${(row.left - panel.left).toStringAsFixed(2)} '
        'scaledGapX=${(row.left - panel.left - (scaledW - row.width) / 2).toStringAsFixed(2)} '
        'scaledGapY=${(row.top - panel.top - (scaledH - row.height) / 2).toStringAsFixed(2)} '
        '(panel border 1px, so the hover fill sits this far from its outer edge)',
      );

      expect(clickA.$1, 0, reason: 'a mouse click must not leave row A lit');
      expect(keyA.$1, greaterThan(0), reason: 'keyboard focus shows a fill');
      expect(keyA.$2, greaterThan(0), reason: 'keyboard focus shows the edge');
      // Once the mouse moves, the focused row no longer stays lit next to
      // the hovered one (the "two rows lit, one with a lighter edge" case).
      expect(tabA, (0.0, 0.0), reason: 'focus mark hides after mouse use');
      expect(returnA, (0.0, 0.0), reason: 'focus handed back stays unlit');
      expect(returnB, (0.0, 0.0), reason: 'no row lit with the mouse away');
      // Windows drops the 1.008 lift: the hovered row keeps its size, so its
      // fill stays clear of the panel border.
      final scale = tester
          .widget<AnimatedScale>(
            find.descendant(
              of: rowOf('Aniyomi'),
              matching: find.byType(AnimatedScale),
            ),
          )
          .scale;
      expect(scale, 1.0, reason: 'no hover lift on Windows');
    } finally {
      debugDefaultTargetPlatformOverride = null;
      DesktopFocusVisibility.debugReset();
    }
  });
}
