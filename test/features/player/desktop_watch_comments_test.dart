// Windows theater watch page: the comments section sits under the video in
// the left column, and the right panel keeps only the episode list.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/player/player_watch_page.dart';
import 'package:watch_app/features/player/watch_page_info.dart';

/// Two episodes, the first one playing.
const _episodes = [
  WatchPageEpisode(
    index: 0,
    heading: '1. Pilot',
    label: 'Pilot',
    thumb: '',
    current: true,
    number: 1,
  ),
  WatchPageEpisode(
    index: 1,
    heading: '2. Rise',
    label: 'Rise',
    thumb: '',
    current: false,
    number: 2,
  ),
];

/// Minimal watch page; every callback is a no-op.
PlayerWatchPage _page() => PlayerWatchPage(
  video: const ColoredBox(color: Colors.black),
  header: const WatchPageHeader(
    title: 'Pilot',
    subtitle: 'Show · S1 E1',
    description: 'A great episode.',
  ),
  showTitle: 'Show',
  positionStream: const Stream.empty(),
  durationStream: const Stream.empty(),
  playingStream: const Stream.empty(),
  initialPlaying: false,
  initialPosition: Duration.zero,
  initialDuration: const Duration(minutes: 24),
  hasPrevious: false,
  nextLabel: 'S1 E2',
  nextTitle: 'Rise',
  autoplay: true,
  episodes: _episodes,
  onTogglePlay: () {},
  onSeek: (_) {},
  onPrevious: () {},
  onNext: () {},
  onFullscreen: () {},
  onBack: () {},
  onServer: () {},
  onAudio: () {},
  onSubtitles: () {},
  onMore: () {},
  onOpenEpisode: (_) {},
  onComments: () {},
  onAutoplayChanged: (_) {},
);

void main() {
  /// Sizes the test window so the given layout (two columns or stacked) is used.
  Future<void> setSize(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('comments sit under the video in the left column', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await setSize(tester, const Size(1600, 1400));
    await tester.pumpWidget(MaterialApp(home: _page()));
    await tester.pump();

    final comments = find.byKey(const ValueKey('watch-comments'));
    expect(comments, findsOneWidget);
    expect(find.text('Coming soon'), findsOneWidget);
    // No comments tab in the side panel any more; episodes stay there.
    expect(find.byKey(const ValueKey('watch-tab-comments')), findsNothing);
    expect(find.byKey(const ValueKey('watch-tab-episodes')), findsOneWidget);
    expect(find.byKey(const ValueKey('watch-episode-list')), findsOneWidget);

    final video = tester.getRect(find.byKey(const ValueKey('watch-video')));
    final title = tester.getRect(find.byKey(const ValueKey('watch-title')));
    final box = tester.getRect(comments);
    final list = tester.getRect(
      find.byKey(const ValueKey('watch-episode-list')),
    );
    // Below the video and its title, left aligned with the video, and left
    // of the episode panel.
    expect(box.top, greaterThan(video.bottom));
    expect(box.top, greaterThan(title.bottom));
    expect(box.left, closeTo(video.left, 0.5));
    expect(box.width, closeTo(video.width, 0.5));
    expect(box.right, lessThan(list.left));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('episodes tab stays selected and the list stays put', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await setSize(tester, const Size(1600, 900));
    await tester.pumpWidget(MaterialApp(home: _page()));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('watch-tab-episodes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('watch-episode-list')), findsOneWidget);
    expect(find.text('E1 · Now playing'), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('narrow window keeps comments in the scrolling video column', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await setSize(tester, const Size(800, 900));
    await tester.pumpWidget(MaterialApp(home: _page()));
    await tester.pump();

    // The stacked layout builds the comments lazily in the video column; it
    // is reachable by scrolling and the episode list still sits below.
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('watch-comments')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byKey(const ValueKey('watch-comments')), findsOneWidget);
    expect(find.byKey(const ValueKey('watch-episode-list')), findsOneWidget);
    debugDefaultTargetPlatformOverride = null;
  });
}
