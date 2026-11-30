// Windows first run: the three-page sources introduction (brand, how sources
// work, then "Add sources now" / "I'll do it later") instead of the account
// onboarding, and Settings > How it works without "Replay onboarding".

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/features/onboarding/desktop_sources_onboarding.dart';
import 'package:watch_app/features/onboarding/how_it_works.dart';
import 'package:watch_app/features/onboarding/onboarding_screen.dart';

void main() {
  setUp(() {
    GetIt.instance.registerSingleton<AppMode>(const AppMode(isTv: false));
  });

  tearDown(() async {
    await GetIt.instance.reset();
  });

  testWidgets('Windows shows the sources introduction and waits for the user', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1366, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var done = false;
    await tester.pumpWidget(
      MaterialApp(home: OnboardingScreen(onDone: () => done = true)),
    );
    expect(find.byType(DesktopSourcesOnboarding), findsOneWidget);
    expect(find.text('Good to have you here.'), findsOneWidget);

    // The account flow's timed hand-off must not run on Windows.
    await tester.pump(const Duration(seconds: 3));
    expect(done, isFalse);

    // Page 2 (how sources work), then page 3 with the two hand-offs.
    await tester.tap(find.byIcon(Icons.arrow_forward_rounded));
    await tester.pumpAndSettle();
    expect(find.text("You choose what's inside"), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_forward_rounded));
    await tester.pumpAndSettle();
    expect(find.text('Add sources now'), findsOneWidget);

    // No Hive box is open, so saving the flag fails; the user still gets
    // through.
    await tester.tap(find.text("I'll do it later"));
    await tester.pumpAndSettle();
    expect(done, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('phone keeps the account onboarding', (tester) async {
    await tester.pumpWidget(MaterialApp(home: OnboardingScreen(onDone: () {})));
    expect(find.byType(DesktopSourcesOnboarding), findsNothing);
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('How it works has no Replay onboarding on Windows', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: HowItWorksScreen()));
    expect(find.text('Replay onboarding'), findsNothing);
    expect(find.byType(HowItWorksView), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('How it works keeps Replay onboarding on the phone', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: HowItWorksScreen()));
    expect(find.text('Replay onboarding'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
