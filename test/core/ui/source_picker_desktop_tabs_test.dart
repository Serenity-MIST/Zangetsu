// The Select source sheet's ecosystem tabs on Windows: a rounded accent
// pill under the selected tab and a rounded hover, never Material's square
// grey overlay block.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/desktop/desktop_sheet.dart';
import 'package:watch_app/core/di/injector.dart' show sl;
import 'package:watch_app/core/ui/source_switcher.dart';
import 'package:watch_app/l10n/app_localizations.dart';

import '../../support/picker_deps.dart';

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// Pumps the tabs inside a [DefaultTabController], like the sheet does.
  Future<TabController> pumpTabs(WidgetTester tester) async {
    late TabController controller;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DefaultTabController(
            length: 3,
            child: Builder(
              builder: (context) {
                controller = DefaultTabController.of(context);
                return const SourcePickerDesktopTabs(
                  tabs: ['All', 'CloudStream', 'Aniyomi'],
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('selected tab sits on a rounded pill, no square overlay', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await pumpTabs(tester);
    final bar = tester.widget<TabBar>(
      find.byKey(const ValueKey('source-picker-desktop-tabs')),
    );
    final indicator = bar.indicator! as BoxDecoration;
    expect(indicator.borderRadius, SourcePickerDesktopTabs.pillRadius);
    expect(bar.indicatorSize, TabBarIndicatorSize.tab);
    // Hover / focus ink is clipped to the same pill shape.
    expect(bar.splashBorderRadius, SourcePickerDesktopTabs.pillRadius);
    expect(bar.splashFactory, NoSplash.splashFactory);
    expect(bar.overlayColor!.resolve(<WidgetState>{}), Colors.transparent);
    expect(
      bar.overlayColor!.resolve({WidgetState.hovered}),
      isNot(Colors.transparent),
    );
    expect(bar.dividerHeight, 0);
    expect(tester.takeException(), isNull);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('tapping a tab drives the sheet tab controller', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final controller = await pumpTabs(tester);
    expect(controller.index, 0);
    await tester.tap(find.text('Aniyomi'));
    await tester.pumpAndSettle();
    expect(controller.index, 2);
    debugDefaultTargetPlatformOverride = null;
  });

  group('real Select source sheet', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('picker_tabs_test');
      Hive.init(tempDir.path);
      await registerPickerDeps(
        aniyomi: [aniSource(id: 1, name: 'Ani One')],
      );
    });

    tearDown(() async {
      await disposePickerDeps();
      await sl.reset();
      await Hive.close();
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    });

    /// Pumps a [SourceSwitcher] chip and taps it, opening the real picker
    /// through `showAdaptiveSheet` (Windows side panel or phone sheet).
    Future<void> openPicker(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SourceSwitcher(currentId: 'ani:1', onChanged: (_) {}),
          ),
        ),
      );
      await tester.tap(find.byType(SourceSwitcher));
      await tester.pumpAndSettle();
    }

    testWidgets('Windows side panel uses the rounded desktop tabs', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      await openPicker(tester);
      expect(find.byType(DesktopSheetScope), findsWidgets);
      expect(
        find.byKey(const ValueKey('source-picker-desktop-tabs')),
        findsOneWidget,
      );
      expect(find.byType(BottomSheet), findsNothing);
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('phone sheet keeps the plain tab bar', (tester) async {
      await openPicker(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.byType(DesktopSheetScope), findsNothing);
      expect(
        find.byKey(const ValueKey('source-picker-desktop-tabs')),
        findsNothing,
      );
      expect(find.byType(TabBar), findsOneWidget);
    });
  });
}
