import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_row_scroller.dart';
import 'package:watch_app/core/desktop/desktop_smooth_scroll.dart';
import 'package:watch_app/core/ui/desktop_media_card.dart';

/// Ring colour of a card that is neither hovered nor focused.
const _idleRing = Color(0xFF2A3038);

/// The picture inside the test card, used to find the card's focus node.
const _art = ValueKey('ring-test-art');

/// Runs [body] as a widget test on the Windows target platform.
void _windowsTest(String description, WidgetTesterCallback body) => testWidgets(
  description,
  variant: TargetPlatformVariant.only(TargetPlatform.windows),
  body,
);

/// Windows: clicks on sideways rows are not lost to tiny drags or to the
/// row's own animations, and a card's hover and focus rings stay apart.
void main() {
  // The Windows target platform comes from each test's variant, which the
  // test framework sets and resets around the test body.
  setUp(DesktopFocusRingMode.reset);
  tearDown(DesktopFocusRingMode.reset);

  /// A 400 px row of 30 cards of 100 px, each counting its taps.
  Widget row(ScrollController c, List<int> taps) => MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          height: 100,
          width: 400,
          child: DesktopRowScroller(
            controller: c,
            child: ListView.builder(
              controller: c,
              scrollDirection: Axis.horizontal,
              itemCount: 30,
              itemBuilder: (_, i) => SizedBox(
                width: 100,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps.add(i),
                  child: Text('$i'),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  /// A mouse resting at [at], so the row shows its arrows.
  Future<TestGesture> mouseAt(WidgetTester tester, Offset at) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: at);
    await mouse.moveTo(at);
    await tester.pump();
    return mouse;
  }

  group('row clicks', () {
    _windowsTest('a click with a few pixels of mouse movement still taps', (
      tester,
    ) async {
      final c = ScrollController();
      addTearDown(c.dispose);
      final taps = <int>[];
      await tester.pumpWidget(row(c, taps));
      await tester.pump();
      final mouse = await mouseAt(tester, const Offset(150, 50));
      await mouse.down(const Offset(150, 50));
      await tester.pump();
      await mouse.moveTo(const Offset(155, 51));
      await tester.pump();
      await mouse.up();
      await tester.pump();
      expect(taps, [1]);
      expect(c.offset, 0);
    });

    _windowsTest('a real mouse drag scrolls the row and cancels the click', (
      tester,
    ) async {
      final c = ScrollController();
      addTearDown(c.dispose);
      final taps = <int>[];
      await tester.pumpWidget(row(c, taps));
      await tester.pump();
      final mouse = await mouseAt(tester, const Offset(250, 50));
      await mouse.down(const Offset(250, 50));
      await tester.pump();
      for (var x = 240.0; x >= 150; x -= 10) {
        await mouse.moveTo(Offset(x, 50));
        await tester.pump(const Duration(milliseconds: 200));
      }
      await mouse.up();
      await tester.pumpAndSettle();
      expect(taps, isEmpty);
      expect(c.offset, greaterThan(50));
    });

    _windowsTest('Home shelf cards take clicks while an arrow page slides', (
      tester,
    ) async {
      // Home shelves use the smooth controller, whose animation keeps the
      // cards taking clicks.
      final c = DesktopSmoothScrollController();
      addTearDown(c.dispose);
      final taps = <int>[];
      await tester.pumpWidget(row(c, taps));
      await tester.pump();
      final mouse = await mouseAt(tester, const Offset(150, 50));
      await mouse.down(
        tester.getCenter(find.byIcon(Icons.chevron_right_rounded)),
      );
      await mouse.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(c.position.isScrollingNotifier.value, isTrue);
      final before = taps.length;
      await mouse.down(const Offset(150, 50));
      await mouse.up();
      await tester.pump();
      expect(taps.length, before + 1);
      await tester.pumpAndSettle();
    });

    _windowsTest('a row settling on a card edge does not block clicks', (
      tester,
    ) async {
      final c = DesktopSmoothScrollController();
      addTearDown(c.dispose);
      final taps = <int>[];
      await tester.pumpWidget(row(c, taps));
      await tester.pump();
      // What the Home Continue row does after a scroll stops mid-card.
      c.animateTo(
        300,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(c.position.isScrollingNotifier.value, isTrue);
      final mouse = await mouseAt(tester, const Offset(150, 50));
      await mouse.down(const Offset(150, 50));
      await mouse.up();
      await tester.pump();
      expect(taps, hasLength(1));
      await tester.pumpAndSettle();
    });

    _windowsTest('the shared row behaviour leaves the mouse to the slop drag', (
      tester,
    ) async {
      expect(
        const DesktopDragScrollBehavior().dragDevices,
        isNot(contains(PointerDeviceKind.mouse)),
      );
      expect(
        const DesktopDragScrollBehavior().dragDevices,
        contains(PointerDeviceKind.touch),
      );
    });
  });

  group('card hover and focus rings', () {
    Widget card() => MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 120,
            height: 180,
            child: DesktopMediaSurface(
              onTap: () {},
              child: const ColoredBox(key: _art, color: Colors.blue),
            ),
          ),
        ),
      ),
    );

    /// The colour of the card's ring once its fade finished.
    Future<Color?> ring(WidgetTester tester) async {
      await tester.pumpAndSettle();
      final box = tester.widget<AnimatedContainer>(
        find.byType(AnimatedContainer),
      );
      final deco = box.foregroundDecoration as BoxDecoration?;
      return (deco?.border as Border?)?.top.color;
    }

    FocusNode cardFocus(WidgetTester tester) =>
        Focus.of(tester.element(find.byKey(_art)));

    _windowsTest('focus that did not come from the keyboard shows no ring', (
      tester,
    ) async {
      await tester.pumpWidget(card());
      // Like focus coming back to a card after its menu or dialog closed.
      cardFocus(tester).requestFocus();
      await tester.pump();
      expect(cardFocus(tester).hasFocus, isTrue);
      expect(await ring(tester), _idleRing);
    });

    _windowsTest('keyboard navigation shows the ring, a click hides it', (
      tester,
    ) async {
      await tester.pumpWidget(card());
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(cardFocus(tester).hasFocus, isTrue);
      expect(await ring(tester), isNot(_idleRing));
      // A press somewhere else on the page switches back to pointer mode.
      await tester.tapAt(const Offset(500, 500), kind: PointerDeviceKind.mouse);
      expect(await ring(tester), _idleRing);
    });

    _windowsTest(
      'hover shows the ring and leaving clears it even when focused',
      (tester) async {
        await tester.pumpWidget(card());
        cardFocus(tester).requestFocus();
        await tester.pump();
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        addTearDown(mouse.removePointer);
        await mouse.addPointer(location: const Offset(500, 500));
        await mouse.moveTo(const Offset(60, 90));
        expect(await ring(tester), isNot(_idleRing));
        await mouse.moveTo(const Offset(500, 500));
        expect(await ring(tester), _idleRing);
      },
    );

    testWidgets(
      'Android keeps the shared hover and focus flag',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        await tester.pumpWidget(card());
        cardFocus(tester).requestFocus();
        await tester.pumpAndSettle();
        final box = tester.widget<AnimatedContainer>(
          find.byType(AnimatedContainer),
        );
        final color =
            ((box.decoration as BoxDecoration?)?.border as Border?)?.top.color;
        expect(color, isNot(_idleRing));
      },
    );
  });
}
