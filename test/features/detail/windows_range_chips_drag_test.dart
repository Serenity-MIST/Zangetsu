// Windows episode range chips: the plain chip row of the desktop build
// (no arrow buttons), dragged by the mouse only after a few pixels so a
// click with a slightly moving mouse still picks the chip, with Shift+wheel
// and trackpad scrolling as before.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/desktop/desktop_row_scroller.dart';
import 'package:watch_app/features/detail/detail_screen.dart'
    show WindowsRangeChipsDrag;

/// Runs [body] as a widget test on the Windows target platform.
void _windowsTest(String description, WidgetTesterCallback body) => testWidgets(
  description,
  variant: TargetPlatformVariant.only(TargetPlatform.windows),
  body,
);

void main() {
  /// A 400 px row of 30 chips of 100 px, each recording its taps, and the
  /// row's controller handed out through [onController].
  Widget row(List<int> taps, void Function(ScrollController) onController) =>
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              height: 42,
              width: 400,
              child: WindowsRangeChipsDrag(
                builder: (controller) {
                  onController(controller);
                  return ListView.builder(
                    controller: controller,
                    scrollDirection: Axis.horizontal,
                    itemCount: 30,
                    itemBuilder: (_, i) => SizedBox(
                      width: 100,
                      child: InkWell(
                        onTap: () => taps.add(i),
                        child: Center(child: Text('$i')),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );

  _windowsTest('a click with a few pixels of mouse movement picks the chip', (
    tester,
  ) async {
    final taps = <int>[];
    late ScrollController c;
    await tester.pumpWidget(row(taps, (x) => c = x));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.down(const Offset(150, 20));
    await tester.pump();
    await mouse.moveTo(const Offset(155, 21));
    await tester.pump();
    await mouse.up();
    await tester.pumpAndSettle();
    expect(taps, [1]);
    expect(c.offset, 0);
  });

  _windowsTest('a real mouse drag still scrolls the row', (tester) async {
    final taps = <int>[];
    late ScrollController c;
    await tester.pumpWidget(row(taps, (x) => c = x));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.down(const Offset(300, 20));
    await tester.pump();
    for (var x = 290.0; x >= 100; x -= 10) {
      await mouse.moveTo(Offset(x, 20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouse.up();
    await tester.pumpAndSettle();
    expect(c.offset, greaterThan(150));
    expect(taps, isEmpty);
  });

  _windowsTest('the trackpad can still drag the row', (tester) async {
    late ScrollController c;
    await tester.pumpWidget(row(<int>[], (x) => c = x));
    final pad = await tester.createGesture(kind: PointerDeviceKind.trackpad);
    addTearDown(pad.removePointer);
    await pad.panZoomStart(const Offset(300, 20));
    await pad.panZoomUpdate(const Offset(300, 20), pan: const Offset(-120, 0));
    await pad.panZoomEnd();
    await tester.pumpAndSettle();
    expect(c.offset, greaterThan(0));
  });

  _windowsTest('Shift+wheel scrolls the row sideways', (tester) async {
    late ScrollController c;
    await tester.pumpWidget(row(<int>[], (x) => c = x));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(const Offset(200, 20)));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(c.offset, greaterThan(0));
  });

  _windowsTest('the chip row has no arrow buttons, as before', (tester) async {
    await tester.pumpWidget(row(<int>[], (_) {}));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(200, 20));
    await mouse.moveTo(const Offset(200, 20));
    await tester.pumpAndSettle();
    expect(find.byType(DesktopRowScroller), findsNothing);
    expect(find.byType(DesktopRowMouseDrag), findsOneWidget);
    expect(find.byIcon(Icons.chevron_left_rounded), findsNothing);
    expect(find.byIcon(Icons.chevron_right_rounded), findsNothing);
  });
}
