import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/ui/desktop_settings_surface.dart';
import 'package:watch_app/features/settings/desktop_settings_slider.dart';
import 'package:watch_app/features/sources/sources_desktop_kit.dart';

/// Height of one test row (fixed so the mouse path is predictable).
const double _rowHeight = 80;

/// Hover paint one settings row shows on a single frame.
class _RowPaint {
  _RowPaint(this.fillAlpha, this.scale, this.inkHighlights);

  /// Alpha of the AnimatedContainer fill (0 = no hover fill).
  final double fillAlpha;

  /// Current AnimatedScale value (1 = resting).
  final double scale;

  /// Ink highlights (InkWell hover highlight) still alive on the row.
  final int inkHighlights;

  /// True when any of the three hover layers is still visible.
  bool get lit => fillAlpha > 0 || (scale - 1).abs() > 1e-6 || inkHighlights > 0;

  @override
  String toString() =>
      'fill=${fillAlpha.toStringAsFixed(3)} scale=${scale.toStringAsFixed(4)} '
      'ink=$inkHighlights';
}

/// Reads the hover paint of the row titled [title].
_RowPaint _paintOf(WidgetTester tester, String title) {
  final row = find.ancestor(
    of: find.text(title),
    matching: find.byType(GraphiteSettingsControl),
  );
  final container = tester.widget<Container>(
    find
        .descendant(
          of: find.descendant(of: row, matching: find.byType(AnimatedContainer)),
          matching: find.byType(Container),
        )
        .first,
  );
  final fill = (container.decoration as BoxDecoration?)?.color;
  final scale = tester
      .widget<ScaleTransition>(
        find.descendant(of: row, matching: find.byType(ScaleTransition)).first,
      )
      .scale
      .value;
  final inkContext = tester.element(
    find.descendant(of: row, matching: find.byType(InkWell)).first,
  );
  final controller = Material.of(inkContext) as dynamic;
  final List<InkFeature> features =
      (controller.debugInkFeatures as List<InkFeature>?) ?? const [];
  final highlights = features.whereType<InkHighlight>().length;
  return _RowPaint(fill?.a ?? 0, scale, highlights);
}

/// Windows Settings > Sources > Providers hub: moving the mouse quickly down
/// the rows must light only the row under the pointer, with no trail on rows
/// it just left.
void main() {
  const titles = ['CloudStream', 'Aniyomi', 'Mihon', 'LNReader'];

  Widget hub() => MaterialApp(
    theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
    home: Scaffold(
      body: DesktopSettingsScope(
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 800,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // The hub shows each ecosystem as its own one-row panel,
                // stacked with no gap the mouse could rest in.
                for (final t in titles)
                  GraphiteSettingsPanel(
                    margin: EdgeInsets.zero,
                    children: [
                      SizedBox(
                        height: _rowHeight,
                        child: GraphiteSettingsControl(
                          icon: Icons.extension_rounded,
                          title: t,
                          onTap: () {},
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('quick move down the Providers hub lights one row at a time', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.pumpWidget(hub());
      await tester.pumpAndSettle();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, -50));
      addTearDown(mouse.removePointer);

      final rects = [
        for (final t in titles)
          tester.getRect(
            find.ancestor(
              of: find.text(t),
              matching: find.byType(GraphiteSettingsControl),
            ),
          ),
      ];

      var frame = 0;
      var multiFrames = 0;
      var maxLit = 0;
      var wrongFrames = 0;
      final log = <String>[];

      /// Pumps [count] 16 ms frames while the pointer rests on row [target].
      Future<void> frames(int target, int count) async {
        for (var i = 0; i < count; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          frame++;
          final paints = [for (final t in titles) _paintOf(tester, t)];
          final lit = [
            for (var r = 0; r < titles.length; r++)
              if (paints[r].lit) r,
          ];
          if (lit.length > maxLit) maxLit = lit.length;
          if (lit.length > 1) multiFrames++;
          if (!lit.contains(target)) wrongFrames++;
          log.add(
            'frame $frame (+${frame * 16} ms) pointer=row$target lit=$lit '
            '${[for (var r = 0; r < titles.length; r++) 'r$r{${paints[r]}}'].join(' ')}',
          );
        }
      }

      // Row 1 -> row 2 -> row 3 -> row 4, two frames (32 ms) on each, the
      // speed of a quick flick down the list, then rest on the last row.
      for (var r = 0; r < titles.length; r++) {
        await mouse.moveTo(rects[r].center);
        await frames(r, r == titles.length - 1 ? 16 : 2);
      }

      // ignore: avoid_print
      debugPrint(log.join('\n'));
      // ignore: avoid_print
      debugPrint(
        'TRAIL SUMMARY: frames=$frame multiLitFrames=$multiFrames '
        '(${multiFrames * 16} ms) maxLitRows=$maxLit '
        'framesWithoutPointerRowLit=$wrongFrames',
      );

      expect(maxLit, lessThanOrEqualTo(1), reason: 'rows left behind stay lit');
      expect(wrongFrames, 0, reason: 'the row under the pointer must light now');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a hovered settings row keeps its lit colour on Windows', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.pumpWidget(hub());
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, -50));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(
          find.ancestor(
            of: find.text(titles.first),
            matching: find.byType(GraphiteSettingsControl),
          ),
        ),
      );
      await tester.pump();
      final row = find.ancestor(
        of: find.text(titles.first),
        matching: find.byType(GraphiteSettingsControl),
      );
      final container = tester.widget<Container>(
        find
            .descendant(
              of: find.descendant(
                of: row,
                matching: find.byType(AnimatedContainer),
              ),
              matching: find.byType(Container),
            )
            .first,
      );
      final fill = (container.decoration! as BoxDecoration).color!;
      // One layer now: the row fill with the theme's hover shade folded in,
      // the same colour the fill plus the InkWell shade used to add up to.
      final theme = Theme.of(tester.element(row));
      expect(
        fill,
        Color.alphaBlend(theme.hoverColor, GraphiteSettingsColors.rowHover),
      );
      // The InkWell paints no shade of its own on top.
      final controller =
          Material.of(
                tester.element(
                  find.descendant(of: row, matching: find.byType(InkWell)).first,
                ),
              )
              as dynamic;
      final features =
          (controller.debugInkFeatures as List<InkFeature>?) ?? const [];
      for (final h in features.whereType<InkHighlight>()) {
        expect(h.color.a, 0, reason: 'second hover layer on the row');
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('phone / TV keep the 160 ms settings row fade', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      await tester.pumpWidget(hub());
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, -50));
      addTearDown(mouse.removePointer);
      Rect rect(String t) => tester.getRect(
        find.ancestor(
          of: find.text(t),
          matching: find.byType(GraphiteSettingsControl),
        ),
      );
      await mouse.moveTo(rect(titles[0]).center);
      await tester.pumpAndSettle();
      await mouse.moveTo(rect(titles[1]).center);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      // Unchanged off Windows: the row just left is still fading out.
      final left = _paintOf(tester, titles[0]);
      expect(left.fillAlpha, greaterThan(0));
      expect(left.scale, greaterThan(1));
      await tester.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Windows settings slider rows light one at a time', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const sliders = ['Font size', 'Line height', 'Margin'];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
          home: Scaffold(
            body: ListView(
              children: [
                for (final t in sliders)
                  DesktopSettingsSlider(
                    icon: Icons.tune_rounded,
                    title: t,
                    value: 16,
                    min: 10,
                    max: 40,
                    divisions: 30,
                    format: (v) => '${v.round()}',
                    onChangeEnd: (_) {},
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder rowOf(String t) => find.ancestor(
        of: find.text(t),
        matching: find.byType(DesktopSettingsSlider),
      );

      /// True while the slider row titled [t] shows any hover paint.
      bool lit(String t) {
        final c = tester.widget<Container>(
          find
              .descendant(
                of: find.descendant(
                  of: rowOf(t),
                  matching: find.byType(AnimatedContainer),
                ),
                matching: find.byType(Container),
              )
              .first,
        );
        final fill = (c.decoration as BoxDecoration?)?.color?.a ?? 0;
        final scale = tester
            .widget<ScaleTransition>(
              find
                  .descendant(
                    of: rowOf(t),
                    matching: find.byType(ScaleTransition),
                  )
                  .first,
            )
            .scale
            .value;
        return fill > 0 || (scale - 1).abs() > 1e-6;
      }

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1100, 790));
      addTearDown(mouse.removePointer);
      for (var r = 0; r < sliders.length; r++) {
        // Rest on the label side of the row, away from the slider itself.
        final rect = tester.getRect(rowOf(sliders[r]));
        await mouse.moveTo(Offset(rect.left + 60, rect.center.dy));
        for (var f = 0; f < 3; f++) {
          await tester.pump(const Duration(milliseconds: 16));
          final litRows = [
            for (final t in sliders)
              if (lit(t)) t,
          ];
          expect(litRows, [sliders[r]], reason: 'frame $f on row $r');
        }
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Windows source list rows light one at a time, one layer', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      const names = ['Source A', 'Source B', 'Source C'];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
          home: Scaffold(
            body: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final n in names)
                  DesktopSourceRow(
                    child: InkWell(
                      onTap: () {},
                      child: SizedBox(height: 56, child: Text(n)),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder rowOf(String n) => find.ancestor(
        of: find.text(n),
        matching: find.byType(DesktopSourceRow),
      );

      /// Alpha of the row highlight drawn by DesktopSourceRow.
      double fillOf(String n) {
        final c = tester.widget<Container>(
          find
              .descendant(
                of: find.descendant(
                  of: rowOf(n),
                  matching: find.byType(AnimatedContainer),
                ),
                matching: find.byType(Container),
              )
              .first,
        );
        return (c.decoration as BoxDecoration?)?.color?.a ?? 0;
      }

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(400, 590));
      addTearDown(mouse.removePointer);
      for (var r = 0; r < names.length; r++) {
        await mouse.moveTo(tester.getCenter(rowOf(names[r])));
        for (var f = 0; f < 3; f++) {
          await tester.pump(const Duration(milliseconds: 16));
          final litRows = [
            for (final n in names)
              if (fillOf(n) > 0) n,
          ];
          expect(litRows, [names[r]], reason: 'frame $f on row $r');
          // The child InkWell paints no second (visible) hover layer.
          final material =
              Material.of(
                    tester.element(
                      find
                          .descendant(
                            of: rowOf(names[r]),
                            matching: find.byType(InkWell),
                          )
                          .first,
                    ),
                  )
                  as dynamic;
          final features =
              (material.debugInkFeatures as List<InkFeature>?) ?? const [];
          for (final h in features.whereType<InkHighlight>()) {
            expect(h.color.a, 0, reason: 'InkWell shade stacked on the row');
          }
        }
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
