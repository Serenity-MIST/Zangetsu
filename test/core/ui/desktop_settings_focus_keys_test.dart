import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/ui/desktop_hover.dart';
import 'package:watch_app/core/ui/desktop_settings_surface.dart';

/// Repro for the Providers hub "two rows lit" report on Windows: row A
/// (Mangayomi) got focus back after its sub-page closed, the mouse sits on
/// row B (Zangetsu), and then some key that is not a navigation key (Esc to
/// leave a page, Backspace, a modifier from Win+Shift+S / Alt+Tab, typing in
/// the search box) or a window deactivate/activate happens. Only the hovered
/// row may be lit after that. Tab and the arrow keys are real keyboard
/// navigation and must still show the focus mark.
void main() {
  const a = 'Mangayomi';
  const b = 'Zangetsu';
  const titles = [a, b];

  Finder rowOf(String t) => find.ancestor(
    of: find.text(t),
    matching: find.byType(GraphiteSettingsControl),
  );

  /// Fill alpha and accent-edge alpha of the row's decoration.
  (double, double) litOf(WidgetTester tester, String t) {
    final c = tester.widget<Container>(
      find
          .descendant(
            of: find.descendant(
              of: rowOf(t),
              matching: find.byType(AnimatedContainer),
            ),
            matching: find.byType(Container),
          )
          .first,
    );
    final d = c.decoration! as BoxDecoration;
    final border = d.border! as Border;
    return (d.color?.a ?? 0, border.top.color.a);
  }

  /// The hub: two settings rows that open a sub-page, plus a search field.
  Widget hub(GlobalKey<NavigatorState> nav, FocusNode searchFocus) =>
      MaterialApp(
        navigatorKey: nav,
        theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
        home: Scaffold(
          body: DesktopSettingsScope(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                TextField(focusNode: searchFocus),
                const SizedBox(height: 12),
                for (final t in titles) ...[
                  GraphiteSettingsPanel(
                    margin: EdgeInsets.zero,
                    children: [
                      GraphiteSettingsControl(
                        icon: Icons.extension_rounded,
                        title: t,
                        subtitle: 'Extensions',
                        onTap: () => nav.currentState!.push(
                          MaterialPageRoute<void>(
                            builder: (_) => const Scaffold(body: Text('sub')),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
              ],
            ),
          ),
        ),
      );

  /// The mouse of the running case (removed when the case ends).
  TestGesture? activeMouse;

  /// The InkWell focus node of row [t] (nearest Focus above its title).
  FocusNode focusOf(WidgetTester tester, String t) =>
      Focus.of(tester.element(find.text(t)));

  /// Builds the hub on Windows, clicks row A (opens its sub-page), pops the
  /// sub-page, hands focus back to A as the real hub does, then moves the
  /// mouse onto row B. Returns the mouse and the search field focus node.
  Future<(TestGesture, FocusNode)> setUpRestoredA(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final nav = GlobalKey<NavigatorState>();
    final searchFocus = FocusNode();
    addTearDown(searchFocus.dispose);
    await tester.pumpWidget(hub(nav, searchFocus));
    await tester.pumpAndSettle();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(600, 700));
    // Removed when the case ends, so the next case starts with one mouse.
    activeMouse = mouse;

    final centerA = tester.getCenter(rowOf(a));
    await mouse.moveTo(centerA);
    await tester.pumpAndSettle();
    await mouse.down(centerA);
    await mouse.up();
    await tester.pumpAndSettle();
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    // Focus restored to the row the user came back from.
    focusOf(tester, a).requestFocus();
    await tester.pumpAndSettle();

    await mouse.moveTo(tester.getCenter(rowOf(b)));
    await tester.pumpAndSettle();
    expect(focusOf(tester, a).hasPrimaryFocus, isTrue);
    expect(litOf(tester, a), (0.0, 0.0), reason: 'baseline: A unlit');
    return (mouse, searchFocus);
  }

  /// Only the hovered row B is lit; A (focused) shows no fill and no edge.
  void expectOnlyBLit(WidgetTester tester, String label) {
    final litA = litOf(tester, a);
    final litB = litOf(tester, b);
    debugPrint('$label: A=$litA B=$litB visible=${DesktopFocusVisibility.visible}');
    expect(litA, (0.0, 0.0), reason: '$label: focused row A must stay unlit');
    expect(litB.$1, greaterThan(0), reason: '$label: hovered row B is lit');
  }

  /// Every case, run in order inside ONE testWidgets (see the end of main).
  ///
  /// flutter_test clears HardwareKeyboard's handlers when a test ends, but
  /// DesktopFocusVisibility installs its key handler only once per isolate,
  /// so in a second testWidgets no key would reach it and even Tab would
  /// look broken. One test keeps the handler alive for all cases.
  final cases = <(String, Future<void> Function(WidgetTester))>[];

  /// Registers a Windows case; [body] fails by throwing a TestFailure.
  void windowsCase(String name, Future<void> Function(WidgetTester) body) =>
      cases.add((name, body));

  /// A key down then up (no navigation action bound in this hub).
  Future<void> tap(WidgetTester tester, LogicalKeyboardKey key) async {
    await tester.sendKeyDownEvent(key);
    await tester.sendKeyUpEvent(key);
    await tester.pumpAndSettle();
  }

  windowsCase('(a) Escape does not light the restored row', (tester) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.escape);
    expectOnlyBLit(tester, 'ESC');
  });

  windowsCase('(b) Backspace does not light the restored row', (tester) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.backspace);
    expectOnlyBLit(tester, 'BACKSPACE');
  });

  windowsCase('(c) Shift alone does not light the restored row', (
    tester,
  ) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.shiftLeft);
    expectOnlyBLit(tester, 'SHIFT');
  });

  windowsCase('(d) Win+Shift+S does not light the restored row', (
    tester,
  ) async {
    await setUpRestoredA(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expectOnlyBLit(tester, 'WIN+SHIFT+S');
  });

  windowsCase('(e) Alt alone does not light the restored row', (tester) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.altLeft);
    expectOnlyBLit(tester, 'ALT');
  });

  windowsCase('(f) typing in the search field does not light the row', (
    tester,
  ) async {
    final (_, searchFocus) = await setUpRestoredA(tester);
    searchFocus.requestFocus();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'man');
    for (final k in [
      LogicalKeyboardKey.keyM,
      LogicalKeyboardKey.keyA,
      LogicalKeyboardKey.keyN,
    ]) {
      await tap(tester, k);
    }
    // Focus handed back to the row (search reveal / page return).
    focusOf(tester, a).requestFocus();
    await tester.pumpAndSettle();
    expectOnlyBLit(tester, 'TYPING');
  });

  windowsCase('(g) window inactive -> resumed does not light the row', (
    tester,
  ) async {
    await setUpRestoredA(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expectOnlyBLit(tester, 'LIFECYCLE');
  });

  windowsCase(
    '(g2) synthesized modifier down on refocus does not light the row',
    (tester) async {
      await setUpRestoredA(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      // Flutter Windows synthesizes modifier key-downs when it finds a
      // modifier (Shift from Win+Shift+S) held as the window comes back.
      // The engine still delivers key data this way; it is the only route
      // that carries the synthesized flag into HardwareKeyboard.
      // ignore: deprecated_member_use
      ServicesBinding.instance.keyEventManager.handleKeyData(
        ui.KeyData(
          timeStamp: Duration.zero,
          type: ui.KeyEventType.down,
          physical: PhysicalKeyboardKey.shiftLeft.usbHidUsage,
          logical: LogicalKeyboardKey.shiftLeft.keyId,
          character: null,
          synthesized: true,
        ),
      );
      await tester.pumpAndSettle();
      expectOnlyBLit(tester, 'SYNTH SHIFT');
      // The engine still delivers key data this way; it is the only route
      // that carries the synthesized flag into HardwareKeyboard.
      // ignore: deprecated_member_use
      ServicesBinding.instance.keyEventManager.handleKeyData(
        ui.KeyData(
          timeStamp: Duration.zero,
          type: ui.KeyEventType.up,
          physical: PhysicalKeyboardKey.shiftLeft.usbHidUsage,
          logical: LogicalKeyboardKey.shiftLeft.keyId,
          character: null,
          synthesized: true,
        ),
      );
      await tester.pumpAndSettle();
    },
  );

  windowsCase('(h) Tab shows the focus mark', (tester) async {
    await setUpRestoredA(tester);
    // Tab walks the hub's traversal order (the search field is part of it),
    // so press it until a settings row holds focus, at most a full lap.
    String? focusedRow;
    for (var i = 0; i < 3 && focusedRow == null; i++) {
      await tap(tester, LogicalKeyboardKey.tab);
      for (final t in titles) {
        if (focusOf(tester, t).hasPrimaryFocus) focusedRow = t;
      }
    }
    debugPrint(
      'TAB: row=$focusedRow A=${litOf(tester, a)} B=${litOf(tester, b)}',
    );
    expect(focusedRow, isNotNull, reason: 'Tab reaches a settings row');
    expect(
      litOf(tester, focusedRow!).$2,
      greaterThan(0),
      reason: 'Tab shows the accent edge on the focused row',
    );
  });

  windowsCase('(i) arrow keys show the focus mark', (tester) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.arrowDown);
    final edges = [litOf(tester, a).$2, litOf(tester, b).$2];
    debugPrint('ARROW: A=${litOf(tester, a)} B=${litOf(tester, b)}');
    expect(edges.any((e) => e > 0), isTrue, reason: 'arrows show the edge');
  });

  windowsCase('(j) Alt+Left (back shortcut) does not light the row', (
    tester,
  ) async {
    await setUpRestoredA(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tap(tester, LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expectOnlyBLit(tester, 'ALT+LEFT');
  });

  windowsCase('(k) PageDown / End alone do not light the row', (
    tester,
  ) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.pageDown);
    await tap(tester, LogicalKeyboardKey.end);
    expectOnlyBLit(tester, 'PAGEDOWN/END');
    expect(DesktopFocusVisibility.visible, isFalse);
  });

  windowsCase('(l) Shift+Tab shows the focus mark', (tester) async {
    await setUpRestoredA(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tap(tester, LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(DesktopFocusVisibility.visible, isTrue, reason: 'Shift+Tab');
  });

  windowsCase('(m) window deactivate hides marks shown by a key', (
    tester,
  ) async {
    await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.arrowDown);
    expect(DesktopFocusVisibility.visible, isTrue, reason: 'arrow shows');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pumpAndSettle();
    expect(DesktopFocusVisibility.visible, isFalse, reason: 'inactive hides');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(DesktopFocusVisibility.visible, isFalse, reason: 'stays hidden');
  });

  windowsCase('(n) a mouse move hides marks shown by a key', (tester) async {
    final (mouse, _) = await setUpRestoredA(tester);
    await tap(tester, LogicalKeyboardKey.arrowDown);
    expect(DesktopFocusVisibility.visible, isTrue, reason: 'arrow shows');
    await mouse.moveBy(const Offset(4, 0));
    await tester.pumpAndSettle();
    expect(DesktopFocusVisibility.visible, isFalse, reason: 'move hides');
  });

  testWidgets('Windows: which keys light the restored row next to hover', (
    tester,
  ) async {
    final failures = <String>[];
    for (final (name, body) in cases) {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      DesktopFocusVisibility.debugReset();
      // Fresh tree for each case, so focus and hover never carry over.
      await tester.pumpWidget(const SizedBox());
      try {
        await body(tester);
        debugPrint('PASS $name');
      } on TestFailure catch (e) {
        debugPrint('FAIL $name: ${e.message}');
        failures.add(name);
      } finally {
        await activeMouse?.removePointer();
        activeMouse = null;
        debugDefaultTargetPlatformOverride = null;
        DesktopFocusVisibility.debugReset();
      }
    }
    expect(failures, isEmpty, reason: 'cases that leave two rows lit');
  });
}
