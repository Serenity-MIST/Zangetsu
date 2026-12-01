// Windows theater watch page: the playback stats ("stats for nerds") button
// and panel that theatre mode already has.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/features/player/player_watch_page.dart';
import 'package:watch_app/features/player/watch_page_info.dart';

/// Minimal watch page with the stats wiring under test; other callbacks are
/// no-ops.
PlayerWatchPage _page({
  VoidCallback? onInfo,
  bool infoOpen = false,
  Widget? infoPanel,
}) => PlayerWatchPage(
  video: const ColoredBox(color: Colors.black),
  header: const WatchPageHeader(
    title: 'The Fall',
    subtitle: 'Show · S1 E2',
    description: 'A great episode.',
  ),
  positionStream: const Stream.empty(),
  durationStream: const Stream.empty(),
  playingStream: const Stream.empty(),
  // Paused keeps the video chrome (and so the stats button) on screen.
  initialPlaying: false,
  initialPosition: Duration.zero,
  initialDuration: const Duration(minutes: 24),
  hasPrevious: false,
  autoplay: false,
  episodes: const [],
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
  onInfo: onInfo,
  infoOpen: infoOpen,
  infoPanel: infoPanel,
);

/// Hosts the page with its own open flag, the way the player does.
class _Host extends StatefulWidget {
  const _Host();

  @override
  State<_Host> createState() => _HostState();
}

/// State for [_Host]: flips the stats flag on each button press.
class _HostState extends State<_Host> {
  bool _open = false;

  @override
  Widget build(BuildContext context) => _page(
    onInfo: () => setState(() => _open = !_open),
    infoOpen: _open,
    infoPanel: _open ? const Text('stats panel') : null,
  );
}

void main() {
  // Each test also resets this itself: the binding checks it before tearDown.
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  /// Desktop-sized surface so the theater layout is used.
  Future<void> setDesktopSize(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  testWidgets('stats button sits at the top right of the video and toggles '
      'the panel', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await setDesktopSize(tester);
    await tester.pumpWidget(const MaterialApp(home: _Host()));
    await tester.pump();

    final button = find.byKey(const ValueKey('watch-stats'));
    expect(button, findsOneWidget);
    expect(find.text('stats panel'), findsNothing);

    final video = tester.getRect(find.byKey(const ValueKey('watch-video')));
    final rect = tester.getRect(button);
    expect(video.contains(rect.center), isTrue);
    // Top right corner of the video, like theatre mode's top bar button.
    expect(rect.center.dx, greaterThan(video.center.dx));
    expect(rect.center.dy, lessThan(video.center.dy));

    await tester.tap(button);
    await tester.pump();
    expect(find.text('stats panel'), findsOneWidget);
    final panel = tester.getRect(
      find.byKey(const ValueKey('watch-stats-panel')),
    );
    expect(video.contains(panel.topLeft), isTrue);

    await tester.tap(button);
    await tester.pump();
    expect(find.text('stats panel'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('no stats button when no stats fields are picked', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await setDesktopSize(tester);
    await tester.pumpWidget(MaterialApp(home: _page()));
    await tester.pump();

    expect(find.byKey(const ValueKey('watch-stats')), findsNothing);
    expect(find.byKey(const ValueKey('watch-stats-panel')), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });
}
