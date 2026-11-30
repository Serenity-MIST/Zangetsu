// Windows picture-in-picture in the player: the controls drawn in the small
// window, the watch page button with its key in the tooltip, and the I
// shortcut. Phones keep none of it.
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_player_input.dart';
import 'package:watch_app/core/desktop/desktop_shortcut_catalog.dart';
import 'package:watch_app/core/desktop/desktop_shortcuts.dart';
import 'package:watch_app/features/player/desktop_pip_controls.dart';
import 'package:watch_app/features/player/player_watch_page.dart';
import 'package:watch_app/features/player/watch_page_info.dart';
import 'package:watch_app/l10n/app_localizations.dart';

/// Wraps [home] in an app with the real translations.
Widget _app(Widget home) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: home,
);

/// A watch page with inert actions except picture-in-picture.
PlayerWatchPage _page({VoidCallback? onPictureInPicture}) => PlayerWatchPage(
  video: const ColoredBox(color: Colors.black),
  header: const WatchPageHeader(
    title: 'Pilot',
    subtitle: 'Show · E1',
    description: 'Desc',
  ),
  showTitle: 'Show',
  positionStream: const Stream.empty(),
  durationStream: const Stream.empty(),
  playingStream: const Stream.empty(),
  initialPlaying: true,
  initialPosition: Duration.zero,
  initialDuration: const Duration(minutes: 24),
  hasPrevious: false,
  autoplay: true,
  episodes: const [
    WatchPageEpisode(
      index: 0,
      heading: '1. Pilot',
      label: 'Pilot',
      thumb: '',
      current: true,
      number: 1,
    ),
  ],
  onTogglePlay: () {},
  onSeek: (_) {},
  onPrevious: () {},
  onNext: () {},
  onFullscreen: () {},
  onMiniPlayer: () {},
  onPictureInPicture: onPictureInPicture,
  onBack: () {},
  onServer: () {},
  onAudio: () {},
  onSubtitles: () {},
  onMore: () {},
  onOpenEpisode: (_) {},
  onComments: () {},
  onAutoplayChanged: (_) {},
  onShowPage: () {},
);

void main() {
  setUp(() {
    DesktopShortcuts.debugReset();
    registerDefaultDesktopShortcuts();
  });
  tearDown(DesktopShortcuts.debugReset);

  group('picture-in-picture controls', () {
    Future<List<String>> pump(
      WidgetTester tester, {
      bool visible = true,
      StreamController<bool>? playing,
    }) async {
      final log = <String>[];
      await tester.pumpWidget(
        _app(
          Center(
            child: SizedBox(
              width: 480,
              height: 270,
              child: DesktopPipControls(
                visible: visible,
                playingStream: (playing ?? StreamController<bool>()).stream,
                initialPlaying: true,
                onTogglePlay: () => log.add('play'),
                onSeekBy: (s) => log.add('seek $s'),
                onBackToApp: () => log.add('app'),
                onClose: () => log.add('close'),
                onInteract: () => log.add('bump'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      return log;
    }

    testWidgets('every button runs its action and keeps the controls up', (
      tester,
    ) async {
      final log = await pump(tester);
      for (final key in [
        'pip-rewind',
        'pip-play-pause',
        'pip-forward',
        'pip-back-to-app',
        'pip-close',
      ]) {
        await tester.tap(find.byKey(ValueKey(key)));
      }
      expect(log, [
        'seek -10',
        'bump',
        'play',
        'bump',
        'seek 10',
        'bump',
        'app',
        'bump',
        'close',
        'bump',
      ]);
    });

    testWidgets('tooltips name the actions; play / pause follows playback', (
      tester,
    ) async {
      final playing = StreamController<bool>();
      addTearDown(playing.close);
      await pump(tester, playing: playing);
      expect(find.byTooltip('Restore · Esc'), findsOneWidget);
      expect(find.byTooltip('Close'), findsOneWidget);
      expect(find.byTooltip('Rewind 10 seconds'), findsOneWidget);
      expect(find.byTooltip('Forward 10 seconds'), findsOneWidget);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      playing.add(false);
      await tester.pump();
      await tester.pump();
      expect(find.byIcon(Icons.pause_rounded), findsNothing);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    });

    testWidgets('hidden controls let every click through', (tester) async {
      final log = await pump(tester, visible: false);
      await tester.tap(
        find.byKey(const ValueKey('pip-close')),
        warnIfMissed: false,
      );
      expect(log, isEmpty);
    });

    testWidgets('a tiny window still fits every button', (tester) async {
      await tester.pumpWidget(
        _app(
          Center(
            child: SizedBox(
              width: 240,
              height: 135,
              child: DesktopPipControls(
                visible: true,
                playingStream: const Stream.empty(),
                initialPlaying: false,
                onTogglePlay: () {},
                onSeekBy: (_) {},
                onBackToApp: () {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('pip-forward')), findsOneWidget);
    });
  });

  group('watch page button', () {
    Future<void> desktop(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    testWidgets('sits in the video bar with its key in the tooltip', (
      tester,
    ) async {
      await desktop(tester);
      var taps = 0;
      await tester.pumpWidget(_app(_page(onPictureInPicture: () => taps++)));
      await tester.pump();
      // Hover the video so its bar is up.
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(
        location: tester.getCenter(find.byKey(const ValueKey('watch-video'))),
      );
      await gesture.moveBy(const Offset(4, 4));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('watch-pip')));
      expect(taps, 1);
      final button = tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('watch-pip')),
          matching: find.byType(IconButton),
        ),
      );
      expect(button.tooltip, 'Picture-in-picture · I');
      await tester.pump(const Duration(seconds: 3));
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('without an action the button is left out', (tester) async {
      await desktop(tester);
      await tester.pumpWidget(_app(_page()));
      await tester.pump();
      expect(find.byKey(const ValueKey('watch-pip')), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('phone page has no picture-in-picture button', (tester) async {
      await tester.pumpWidget(_app(_page(onPictureInPicture: () {})));
      await tester.pump();
      expect(find.byKey(const ValueKey('watch-pip')), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  group('shortcut', () {
    test('I is picture-in-picture and clashes with no player key', () {
      expect(DesktopShortcuts.describeAll('player.pictureInPicture'), 'I');
      expect(
        DesktopShortcuts.conflictWith(
          'player.pictureInPicture',
          const SingleActivator(LogicalKeyboardKey.keyI),
        ),
        isNull,
      );
      // P stays the previous episode, Ctrl+M the in-app mini player.
      expect(DesktopShortcuts.describeAll('player.previousEpisode'), 'P');
      expect(DesktopShortcuts.describeAll('player.miniPlayer'), 'Ctrl+M');
    });

    testWidgets('pressing I in the player runs the action', (tester) async {
      final log = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopPlayerInput(
            onPlayPause: () {},
            onSeek: (_) {},
            onVolume: (_) {},
            onMute: () {},
            onBack: () {},
            onPictureInPicture: () => log.add('pip'),
            child: const Scaffold(body: SizedBox.expand()),
          ),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      expect(log, ['pip']);
      // The binding follows a remap straight away.
      await DesktopShortcuts.setOverride('player.pictureInPicture', const [
        SingleActivator(LogicalKeyboardKey.keyX),
      ]);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      expect(log, ['pip', 'pip']);
      // DesktopPlayerInput only binds keys on a Windows host.
    }, skip: !Platform.isWindows);
  });
}
