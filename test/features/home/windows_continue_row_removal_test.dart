// Windows removes a Continue card at once, with no dissolve and no glide of
// its neighbours (as before the merge). Phone, TV and iOS keep the dissolve.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/playback/watch_history.dart';
import 'package:watch_app/core/ui/content_row.dart';
import 'package:watch_app/core/ui/disintegrating_poster.dart';
import 'package:watch_app/core/ui/placement_slide.dart';
import 'package:watch_app/features/home/continue_section.dart';

/// A Continue Watching entry for [title].
HistoryEntry _row(String title) => HistoryEntry(
  sourceId: 'src',
  showId: title,
  showTitle: title,
  showUrl: 'https://example.com/$title',
  category: 'sub',
  episodeId: '1',
  episodeNumber: 1,
  episodeUrl: 'https://example.com/$title/ep/1',
  position: Duration.zero,
  duration: const Duration(minutes: 24),
  updatedAt: 0,
);

void main() {
  setUp(() => sl.registerSingleton<AppMode>(const AppMode(isTv: false)));
  tearDown(() => sl.reset());

  /// Pumps the Continue Watching row with [exiting] keys being removed.
  Future<List<String>> pump(WidgetTester t, Set<String> exiting) async {
    final exited = <String>[];
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            slivers: [
              ContinueWatchingRow(
                history: [_row('A'), _row('B'), _row('C')],
                onSeeAll: () {},
                onResume: (_) {},
                onLongPress: (_) {},
                exitingIds: exiting,
                onExited: exited.add,
              ),
            ],
          ),
        ),
      ),
    );
    return exited;
  }

  testWidgets(
    'Windows: a removed Continue card goes at once, with no dissolve',
    (t) async {
      final exited = await pump(t, {'src::B'});
      await t.pump();
      expect(find.byType(DisintegratingPoster), findsNothing);
      expect(find.text('B'), findsNothing);
      expect(find.text('A'), findsOneWidget);
      expect(find.text('C'), findsOneWidget);
      // Home is told right away so it removes the entry from its store.
      expect(exited, ['src::B']);
      // No placement glide on Windows.
      expect(find.byType(PlacementSlide), findsNothing);
      await t.pump(const Duration(seconds: 2));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('Android unchanged: the removed card dissolves first', (t) async {
    await pump(t, {'src::B'});
    await t.pump();
    // The card stays in the row, wrapped in the dissolve.
    expect(find.byType(DisintegratingPoster), findsOneWidget);
    expect(find.text('B'), findsOneWidget);
    expect(find.byType(PlacementSlide), findsWidgets);
    await t.pump(const Duration(seconds: 3));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
    'Windows: ContentRow ignores item keys (no glide when a card leaves)',
    (t) async {
      Widget host(List<String> items) => MaterialApp(
        home: Scaffold(
          body: ContentRow(
            title: 'Row',
            itemWidth: 190,
            itemHeight: 107,
            itemCount: items.length,
            itemKeys: items,
            itemBuilder: (context, index) =>
                Text(items[index], key: ValueKey(items[index])),
          ),
        ),
      );
      await t.pumpWidget(host(['a', 'b', 'c', 'd']));
      await t.pump(const Duration(seconds: 2));
      await t.pumpWidget(host(['a', 'c', 'd']));
      await t.pump(const Duration(milliseconds: 100));
      expect(find.byType(PlacementSlide), findsNothing);
      expect(find.text('b'), findsNothing);
      for (final label in ['a', 'c', 'd']) {
        expect(find.text(label), findsOneWidget);
      }
      await t.pump(const Duration(seconds: 2));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
