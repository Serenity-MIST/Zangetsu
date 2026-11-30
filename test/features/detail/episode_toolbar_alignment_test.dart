// List 11: on the Windows show page the Episodes toolbar (Select, the search
// box, the grid toggle and the more button) must be one height, centred on
// one line, with the same corner radius.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/detail/detail_episodes_desktop.dart';
import 'package:watch_app/features/detail/detail_screen.dart'
    show EpisodeToolbarIconButton;
import 'package:watch_app/l10n/app_localizations.dart';

/// Runs [body] with the UI pretending to be Windows, resetting afterwards.
void _windowsTest(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await body(tester);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

void main() {
  /// Pumps the toolbar controls side by side, as the Episodes header lays
  /// them out, and returns the search box's controller.
  Future<TextEditingController> pumpToolbar(WidgetTester tester) async {
    final ctrl = TextEditingController();
    final focus = FocusNode();
    addTearDown(ctrl.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                EpisodeSelectButton(onPressed: () {}),
                const SizedBox(width: 8),
                EpisodeFilterField(
                  controller: ctrl,
                  focusNode: focus,
                  onChanged: (_) {},
                  onClose: () {},
                ),
                const SizedBox(width: 8),
                EpisodeToolbarIconButton(
                  key: const ValueKey('grid'),
                  icon: Icons.grid_view_rounded,
                  onPressed: (_) {},
                ),
                const SizedBox(width: 8),
                EpisodeToolbarIconButton(
                  key: const ValueKey('more'),
                  icon: Icons.more_vert_rounded,
                  tooltip: 'More',
                  onPressed: (_) {},
                ),
              ],
            ),
          ),
        ),
      ),
    );
    return ctrl;
  }

  /// The drawn pill of the search box.
  Finder searchPill() => find
      .descendant(
        of: find.byType(EpisodeFilterField),
        matching: find.byType(DecoratedBox),
      )
      .first;

  /// Every toolbar control's rect, in order.
  List<Rect> rects(WidgetTester tester) => [
    tester.getRect(find.byKey(EpisodeSelectButton.buttonKey)),
    tester.getRect(searchPill()),
    tester.getRect(
      find
          .descendant(
            of: find.byKey(const ValueKey('grid')),
            matching: find.byType(Material),
          )
          .first,
    ),
    tester.getRect(
      find
          .descendant(
            of: find.byKey(const ValueKey('more')),
            matching: find.byType(Material),
          )
          .first,
    ),
  ];

  _windowsTest('every control is the same height on one centre line', (
    tester,
  ) async {
    await pumpToolbar(tester);
    final all = rects(tester);
    for (final r in all) {
      expect(r.height, EpisodeFilterField.toolbarHeight);
      expect(r.top, all.first.top);
      expect(r.center.dy, all.first.center.dy);
    }
    // The icon buttons are square.
    expect(all[2].width, EpisodeFilterField.toolbarHeight);
    expect(all[3].width, EpisodeFilterField.toolbarHeight);
  });

  _windowsTest('the box keeps its height with text and the clear button', (
    tester,
  ) async {
    await pumpToolbar(tester);
    await tester.enterText(find.byKey(EpisodeFilterField.fieldKey), '12');
    await tester.pump();
    expect(find.byTooltip('Clear filter'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final all = rects(tester);
    expect(all[1].height, EpisodeFilterField.toolbarHeight);
    expect(all[1].center.dy, all.first.center.dy);
    // The clear button fits inside the pill.
    final clear = tester.getRect(find.byTooltip('Clear filter'));
    expect(clear.top, greaterThanOrEqualTo(all[1].top));
    expect(clear.bottom, lessThanOrEqualTo(all[1].bottom));
  });

  _windowsTest('every control uses the same corner radius', (tester) async {
    await pumpToolbar(tester);
    final radius = BorderRadius.circular(EpisodeFilterField.toolbarRadius);
    final pill = tester.widget<DecoratedBox>(searchPill());
    expect((pill.decoration as BoxDecoration).borderRadius, radius);

    final select = tester.widget<TextButton>(
      find.byKey(EpisodeSelectButton.buttonKey),
    );
    final shape =
        select.style!.shape!.resolve(<WidgetState>{}) as RoundedRectangleBorder;
    expect(shape.borderRadius, radius);

    for (final key in const ['grid', 'more']) {
      final material = tester.widget<Material>(
        find
            .descendant(
              of: find.byKey(ValueKey(key)),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(material.borderRadius, radius);
    }
  });

  _windowsTest('clicking the pill edge focuses the search box', (tester) async {
    await pumpToolbar(tester);
    final pill = tester.getRect(searchPill());
    // Just inside the top edge, above the text line.
    await tester.tapAt(Offset(pill.center.dx, pill.top + 2));
    await tester.pump();
    final field = tester.widget<TextField>(
      find.byKey(EpisodeFilterField.fieldKey),
    );
    expect(field.focusNode!.hasFocus, isTrue);
  });

  _windowsTest('toolbar buttons pass their own context to the handler', (
    tester,
  ) async {
    BuildContext? got;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: EpisodeToolbarIconButton(
              icon: Icons.more_vert_rounded,
              tooltip: 'More',
              onPressed: (c) => got = c,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(EpisodeToolbarIconButton));
    expect(got, isNotNull);
    expect(got!.widget, isA<EpisodeToolbarIconButton>());
    expect(find.byTooltip('More'), findsOneWidget);
  });
}
