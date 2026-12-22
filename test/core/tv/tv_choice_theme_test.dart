import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/theme/app_colors.dart';
import 'package:watch_app/core/tv/tv_choice_theme.dart';

void main() {
  testWidgets('focused and picked options look different', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TvChoiceTheme(
            child: SegmentedButton<int>(
              segments: const [
                ButtonSegment(value: 0, label: Text('Small')),
                ButtonSegment(value: 1, label: Text('Default')),
                ButtonSegment(value: 2, label: Text('Large')),
              ],
              selected: const {1},
              onSelectionChanged: (_) {},
            ),
          ),
        ),
      ),
    );

    Color? fill(String label) => tester
        .widget<Material>(
          find
              .ancestor(of: find.text(label), matching: find.byType(Material))
              .first,
        )
        .color;

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(fill('Small'), Colors.white, reason: 'focused');
    expect(fill('Default'), AppColors.accent, reason: 'picked');
    expect(fill('Large'), Colors.transparent);
  });
}
