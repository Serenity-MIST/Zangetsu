// Windows Source Priority page on a wide window: the top cards (preferred
// source, Manual matches, "Sources to try") and the numbered source rows
// share the same left and right edges, capped at the standard Windows
// settings content width.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/playback/source_health_store.dart';
import 'package:watch_app/core/repository/source_repository.dart';
import 'package:watch_app/core/ui/desktop_settings_surface.dart';
import 'package:watch_app/core/zmode/source_order_prefs.dart';
import 'package:watch_app/core/zmode/source_score_store.dart';
import 'package:watch_app/core/zmode/zmode_source_prefs.dart';
import 'package:watch_app/features/settings/desktop_source_priority_row.dart';
import 'package:watch_app/features/settings/source_priority_screen.dart';

/// Offline installed pool for the page.
class _Sources implements SourceRepository {
  @override
  List<({String id, String name})> get loadedSources => const [
    (id: 'first', name: 'Alpha'),
    (id: 'second', name: 'Bravo'),
  ];
  @override
  List<({String id, String name})> get pickableSources => loadedSources;
  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('win_priority_width_');
    Hive.init(directory.path);
    await Hive.openBox<List>(SourceOrderPrefs.boxName, bytes: Uint8List(0));
    await Hive.openBox<String>(ZSourcePrefs.boxName, bytes: Uint8List(0));
    await Hive.openBox<int>(SourceScoreStore.boxName, bytes: Uint8List(0));
    sl.registerSingleton<SourceOrderPrefs>(await SourceOrderPrefs.open());
    sl.registerSingleton<ZSourcePrefs>(await ZSourcePrefs.open());
    sl.registerSingleton<SourceRepository>(_Sources());
    sl.registerSingleton<SourceScoreStore>(await SourceScoreStore.open());
    sl.registerSingleton<SourceHealthStore>(SourceHealthStore());
  });
  tearDown(() async {
    await sl.reset();
    await Hive.close();
    await directory.delete(recursive: true);
  });

  testWidgets(
    'cards and numbered rows end on the same edges on a wide window',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1366, 1600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        const MaterialApp(
          home: DesktopSettingsScope(child: SourcePriorityScreen()),
        ),
      );
      await tester.pumpAndSettle();

      // The panel's outer Container (the panel widget itself is an Align that
      // fills the row, so its own rect is the whole window).
      Rect panelOf(Finder inside) => tester.getRect(
        find
            .descendant(
              of: find
                  .ancestor(
                    of: inside,
                    matching: find.byType(GraphiteSettingsPanel),
                  )
                  .first,
              matching: find.byType(Container),
            )
            .first,
      );
      // The decorated panel box sits inside the panel's own 22px margin.
      Rect decorated(Rect panel) => Rect.fromLTRB(
        panel.left + 22,
        panel.top,
        panel.right - 22,
        panel.bottom,
      );

      final cap = decorated(panelOf(find.text('Sources to try')));
      final manual = decorated(
        panelOf(find.byKey(const ValueKey('source-priority-manual-matches'))),
      );
      final row = tester.getRect(find.byType(DesktopSourcePriorityRow).first);

      expect(cap.width, kDesktopSettingsContentMaxWidth);
      expect(manual.left, cap.left);
      expect(manual.right, cap.right);
      expect(row.left, cap.left);
      expect(row.right, cap.right);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
