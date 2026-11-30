// Settings > Sources (SourcesScreen) opens the Providers hub on every
// platform: on Windows inside the desktop settings look (DesktopProviderScope),
// never the two-pane desktop Sources manager; phone and TV get the same hub.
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

  /// Asserts [built] is the Providers hub wrapped in [DesktopProviderScope].
  void expectHub(Widget built) {
    expect(built, isNot(isA<DesktopSourcesManager>()));
    expect(built, isA<DesktopProviderScope>());
    expect((built as DesktopProviderScope).child, isA<ProvidersHubScreen>());
  }

  testWidgets('Windows: Settings > Sources opens the Providers hub', (
    tester,
  ) async {
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expectHub(await buildSourcesScreen(tester));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('phone: Settings > Sources keeps the Providers hub', (
    tester,
  ) async {
    sl.registerSingleton<AppMode>(const AppMode(isTv: false));
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expectHub(await buildSourcesScreen(tester));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('TV layout on Windows keeps the Providers hub', (tester) async {
    sl.registerSingleton<AppMode>(const AppMode(isTv: true));
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expectHub(await buildSourcesScreen(tester));
    debugDefaultTargetPlatformOverride = null;
  });
}
