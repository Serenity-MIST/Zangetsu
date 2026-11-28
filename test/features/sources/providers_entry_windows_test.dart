// Every "add / manage sources" entry point opens the same page as the
// sidebar Sources icon on Windows (the desktop Sources manager, with Back),
// while phone and TV keep the Providers hub.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/features/sources/desktop_sources_manager.dart';
import 'package:watch_app/features/sources/providers_hub_screen.dart';
import 'package:watch_app/features/sources/sources_desktop_kit.dart';
import 'package:watch_app/features/sources/sources_screen.dart';

void main() {
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await sl.reset();
  });

  /// Builds [SourcesScreen] once and returns what it hands back (without
  /// mounting the page, which would need every source manager registered).
  Future<Widget> buildSourcesScreen(WidgetTester tester) async {
    late Widget built;
    await tester.pumpWidget(
      Builder(
        builder: (context) {
          built = const SourcesScreen().build(context);
          return const SizedBox.shrink();
        },
      ),
    );
    return built;
  }

  testWidgets('Windows: entry points open the desktop Sources manager', (
    tester,
  ) async {
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final entry = providersEntryScreen();
    expect(entry, isA<DesktopSourcesManager>());
    expect((entry as DesktopSourcesManager).showBack, isTrue);
    // Settings > Providers pushes SourcesScreen.
    final built = await buildSourcesScreen(tester);
    expect(built, isA<DesktopSourcesManager>());
    expect((built as DesktopSourcesManager).showBack, isTrue);
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('phone: entry points keep the Providers hub', (tester) async {
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(providersEntryScreen(), isA<ProvidersHubScreen>());
    final built = await buildSourcesScreen(tester);
    expect(built, isA<DesktopProviderScope>());
    expect((built as DesktopProviderScope).child, isA<ProvidersHubScreen>());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('TV layout on Windows keeps the Providers hub', (tester) async {
    sl.registerSingleton<AppMode>(const AppMode(isTv: true));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(providersEntryScreen(), isA<ProvidersHubScreen>());
    final built = await buildSourcesScreen(tester);
    expect(built, isA<DesktopProviderScope>());
    debugDefaultTargetPlatformOverride = null;
  });
}
