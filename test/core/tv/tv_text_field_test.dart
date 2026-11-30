import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/tv/tv_text_field.dart';

void main() {
  Future<void> pumpField(
    WidgetTester tester, {
    bool accessibleNavigation = false,
  }) async {
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(accessibleNavigation: accessibleNavigation),
        child: const MaterialApp(
          home: Scaffold(
            body: TvTextField(autofocus: true),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('TvTextField lands focus without opening the IME', (tester) async {
    await pumpField(tester);

    final field = tester.widget<TextField>(find.byType(TextField));
    // Editable (so OK focus-gain can raise leanback) but edit node is not
    // focused yet — nav focus owns the landing.
    expect(field.readOnly, isFalse);
    expect(field.focusNode!.hasFocus, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
  });

  testWidgets('TvTextField shows the soft keyboard when tapped', (tester) async {
    await pumpField(tester);
    expect(tester.testTextInput.isVisible, isFalse);

    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.pump();

    expect(tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus, isTrue);
    expect(
      tester.testTextInput.isVisible,
      isTrue,
      reason: 'tap must raise the IME on the same text box',
    );
  });
}
