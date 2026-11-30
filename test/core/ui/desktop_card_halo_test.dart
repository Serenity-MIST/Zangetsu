import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_row_scroller.dart';
import 'package:watch_app/core/desktop/desktop_smooth_scroll.dart';
import 'package:watch_app/core/ui/desktop_media_card.dart';

/// Ring colour of a card that is neither hovered nor focused.
const _idleRing = Color(0xFF2A3038);

/// Width of one test card (no gaps, so the card under x is x ~/ 100).
const double _cardWidth = 100;

/// Runs [body] as a widget test on the Windows target platform.
void _windowsTest(String description, WidgetTesterCallback body) => testWidgets(
  description,
  variant: TargetPlatformVariant.only(TargetPlatform.windows),
  body,
);

/// Scroll controller that notes every animated scroll asked of it.
class _RecordingController extends DesktopSmoothScrollController {
  /// Targets passed to [animateTo], in order.
  final List<double> animatedTo = [];

  @override
  Future<void> animateTo(
    double offset, {
    required Duration duration,
    required Curve curve,
  }) {
    animatedTo.add(offset);
    return super.animateTo(offset, duration: duration, curve: curve);
  }
}

/// Windows: the hover ring ("halo") of media cards shows only on the card
/// under the mouse and never trails behind on cards it left.
void main() {
  setUp(DesktopFocusRingMode.reset);
  tearDown(DesktopFocusRingMode.reset);

  /// A 400 px row of 30 media cards, each [_cardWidth] wide.
  Widget row(ScrollController c) => MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          height: 150,
          width: 400,
          child: DesktopRowScroller(
            controller: c,
            child: ListView.builder(
              controller: c,
              scrollDirection: Axis.horizontal,
              itemCount: 30,
              itemBuilder: (_, i) => SizedBox(
                key: ValueKey('card-$i'),
                width: _cardWidth,
                child: DesktopMediaSurface(
                  onTap: () {},
                  child: const ColoredBox(color: Colors.blue),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  /// Indexes of the cards whose ring is painted in anything but the idle
  /// colour right now (mid-fade counts as showing).
  List<int> ringed(WidgetTester tester) {
    final out = <int>[];
    for (var i = 0; i < 30; i++) {
      final card = find.byKey(ValueKey('card-$i'));
      if (card.evaluate().isEmpty) continue;
      final boxes = find.descendant(of: card, matching: find.byType(DecoratedBox));
      for (final e in boxes.evaluate()) {
        final box = e.widget as DecoratedBox;
        if (box.position != DecorationPosition.foreground) continue;
        final deco = box.decoration as BoxDecoration;
        final color = (deco.border as Border?)?.top.color;
        if (color != null && color != _idleRing) out.add(i);
      }
    }
    return out;
  }

  /// The card index under global x [x] at scroll offset [offset].
  int under(double x, double offset) => ((x + offset) / _cardWidth).floor();

  /// A mouse resting at [at].
  Future<TestGesture> mouseAt(WidgetTester tester, Offset at) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: at);
    await mouse.moveTo(at);
    await tester.pump();
    await tester.pump();
    return mouse;
  }

  _windowsTest('moving across cards leaves no ring behind', (tester) async {
    final c = DesktopSmoothScrollController();
    addTearDown(c.dispose);
    await tester.pumpWidget(row(c));
    await tester.pump();
    final mouse = await mouseAt(tester, const Offset(50, 60));
    expect(ringed(tester), [0]);
    for (final x in [150.0, 250.0, 350.0, 250.0, 50.0]) {
      await mouse.moveTo(Offset(x, 60));
      await tester.pump(const Duration(milliseconds: 16));
      expect(ringed(tester), [under(x, 0)], reason: 'mouse at x=$x');
    }
    // Off the row: no ring anywhere, at once.
    await mouse.moveTo(const Offset(600, 400));
    await tester.pump(const Duration(milliseconds: 16));
    expect(ringed(tester), isEmpty);
  });

  _windowsTest('a row scrolling under a still mouse rings one card only', (
    tester,
  ) async {
    final c = DesktopSmoothScrollController();
    addTearDown(c.dispose);
    await tester.pumpWidget(row(c));
    await tester.pump();
    await mouseAt(tester, const Offset(150, 60));
    expect(ringed(tester), [1]);
    for (var offset = 20.0; offset <= 600; offset += 20) {
      c.jumpTo(offset);
      // One frame lays the row out and re-checks hover, the next draws it.
      await tester.pump(const Duration(milliseconds: 16));
      expect(ringed(tester).length, lessThanOrEqualTo(1));
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        ringed(tester),
        [under(150, offset)],
        reason: 'row at offset $offset',
      );
    }
  });

  _windowsTest('a wheel glide under a still mouse never rings two cards', (
    tester,
  ) async {
    final c = DesktopSmoothScrollController();
    addTearDown(c.dispose);
    await tester.pumpWidget(row(c));
    await tester.pump();
    await mouseAt(tester, const Offset(150, 60));
    desktopSmoothScrollBy(c.position, 450);
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(ringed(tester).length, lessThanOrEqualTo(1), reason: 'frame $i');
    }
    await tester.pumpAndSettle();
    expect(ringed(tester), [under(150, c.offset)]);
  });

  _windowsTest('an arrow page goes through the row controller', (
    tester,
  ) async {
    final c = _RecordingController();
    addTearDown(c.dispose);
    await tester.pumpWidget(row(c));
    await tester.pump();
    final mouse = await mouseAt(tester, const Offset(150, 60));
    await tester.pumpAndSettle();
    await mouse.down(tester.getCenter(find.byIcon(Icons.chevron_right_rounded)));
    await mouse.up();
    await tester.pump();
    expect(c.animatedTo, hasLength(1));
    expect(c.animatedTo.single, closeTo(400 * .85, .01));
    // Back on the cards while the page slides: one ring at most per frame.
    await mouse.moveTo(const Offset(150, 60));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(ringed(tester).length, lessThanOrEqualTo(1), reason: 'frame $i');
    }
    await tester.pumpAndSettle();
    expect(ringed(tester), [under(150, c.offset)]);
  });
}
