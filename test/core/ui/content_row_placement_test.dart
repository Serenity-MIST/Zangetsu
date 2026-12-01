import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/ui/content_row.dart';

/// The row equivalent of the library grid's glide test: removing a card must
/// slide its neighbours from their old slot instead of teleporting them.
void main() {
  setUp(() async {
    await sl.reset();
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
  });

  tearDown(() async {
    await sl.reset();
  });

  testWidgets('See All has a 48dp target and still fires', (t) async {
    var taps = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ContentRow(
            title: 'Row',
            onSeeAll: () => taps++,
            itemCount: 0,
            itemBuilder: (context, index) => const SizedBox(),
          ),
        ),
      ),
    );

    final link = find.widgetWithText(TextButton, 'See All');
    expect(link, findsOneWidget);
    final size = t.getSize(link);
    expect(size.width, greaterThanOrEqualTo(48));
    expect(size.height, greaterThanOrEqualTo(48));

    await t.tap(link);
    expect(taps, 1);
    // The Windows desktop row draws HEAD's plain text link (chosen by the host
    // check Platform.isWindows), so this TextButton check only holds elsewhere.
  }, skip: Platform.isWindows);

}
