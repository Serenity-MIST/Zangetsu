// List 12: the "Batch download style" choice never changed the Windows batch
// download window, so Windows leaves it out of Settings > Interface and out
// of the settings search. Phone and TV keep it (the same entry list off
// Windows still shows it).
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/anilist/anilist_service.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/desktop/desktop_prefs.dart';
import 'package:watch_app/core/desktop/desktop_shortcuts.dart';
import 'package:watch_app/core/discord/discord_rpc.dart';
import 'package:watch_app/core/download/download_prefs.dart';
import 'package:watch_app/core/locale/locale_controller.dart';
import 'package:watch_app/core/playback/playback_prefs.dart';
import 'package:watch_app/core/playback/search_prefs.dart';
import 'package:watch_app/core/profiles/viewer_profile.dart';
import 'package:watch_app/core/provider/provider_registry.dart';
import 'package:watch_app/core/reading/reader_prefs.dart';
import 'package:watch_app/core/state/active_source_cubit.dart';
import 'package:watch_app/core/supabase/supabase_service.dart';
import 'package:watch_app/core/theme/app_theme.dart';
import 'package:watch_app/core/theme/theme_controller.dart';
import 'package:watch_app/core/torrent/torrent_prefs.dart';
import 'package:watch_app/core/tracker/mal_service.dart';
import 'package:watch_app/core/tracker/mangabaka_service.dart';
import 'package:watch_app/core/tracker/simkl_service.dart';
import 'package:watch_app/core/ui/desktop_settings_row_target.dart';
import 'package:watch_app/core/ui/nav_prefs.dart';
import 'package:watch_app/core/zmode/match_store.dart';
import 'package:watch_app/features/auth/auth_cubit.dart';
import 'package:watch_app/features/settings/settings_screen.dart';
import 'package:watch_app/l10n/app_localizations.dart';

/// Search prefs with a fixed layout, so the Interface page has a value.
class _StubSearchPrefs extends SearchPrefs {
  @override
  SearchLayout get layout => SearchLayout.vertical;
}

/// A provider registry with no sources.
class _StubProviderRegistry implements ProviderRegistry {
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);

  @override
  List<ProviderRegistryEntry> getAll() => const [];

  @override
  ProviderRegistryEntry? entryFor(String sourceId) => null;

  @override
  Set<String> nsfwSourceIds() => const {};
}

/// What the settings pages read of a tracker that is not signed in.
mixin _SignedOutTracker on ChangeNotifier {
  bool get isConnected => false;
  String? get viewerName => null;
  String? get viewerAvatar => null;
  String? get lastConnectionError => null;
  bool get autoSync => true;
  set autoSync(bool value) {}
}

/// Signed-out AniList.
class _StubAniList extends ChangeNotifier
    with _SignedOutTracker
    implements AniListService {
  @override
  String get displayName => 'AniList';
  @override
  bool get supportsReading => true;
  @override
  bool get signInExpired => false;
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Signed-out MyAnimeList.
class _StubMal extends ChangeNotifier
    with _SignedOutTracker
    implements MalService {
  @override
  String get displayName => 'MyAnimeList';
  @override
  bool get supportsReading => true;
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Signed-out Simkl.
class _StubSimkl extends ChangeNotifier
    with _SignedOutTracker
    implements SimklService {
  @override
  String get displayName => 'Simkl';
  @override
  bool get supportsReading => false;
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Signed-out MangaBaka.
class _StubMangaBaka extends ChangeNotifier
    with _SignedOutTracker
    implements MangaBakaService {
  @override
  String get displayName => 'MangaBaka';
  @override
  bool get supportsReading => true;
  @override
  noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late Directory dir;
  late ActiveSourceCubit activeCubit;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('batch_style_row');
    Hive.init(dir.path);
    // In-memory boxes, so no disk write outlives the test.
    for (final name in [
      DownloadPrefs.boxName,
      TorrentPrefs.boxName,
      ThemeController.boxName,
      LocaleController.boxName,
      PlaybackPrefs.boxName,
      NavPrefs.boxName,
    ]) {
      await Hive.openBox(name, bytes: Uint8List(0));
    }
    await Hive.openBox<dynamic>(DesktopPrefs.boxName, bytes: Uint8List(0));
    await Hive.openBox<dynamic>(DiscordRpc.boxName, bytes: Uint8List(0));
    await Hive.openBox<Map>(MatchStore.boxName, bytes: Uint8List(0));
    DesktopShortcuts.debugReset();
    await DesktopPrefs.init();
    await LocaleController.init();
    await ReaderPrefs.init();
    await NavPrefs.init();
    await ViewerProfileStore.init();
    GetIt.instance
      ..registerSingleton<NavPrefs>(NavPrefs())
      ..registerSingleton<ViewerProfileStore>(ViewerProfileStore())
      ..registerSingleton<AppMode>(AppMode(isTv: false))
      ..registerSingleton<SearchPrefs>(_StubSearchPrefs())
      ..registerSingleton<ProviderRegistry>(_StubProviderRegistry())
      ..registerSingleton<AniListService>(_StubAniList())
      ..registerSingleton<MalService>(_StubMal())
      ..registerSingleton<SimklService>(_StubSimkl())
      ..registerSingleton<MangaBakaService>(_StubMangaBaka())
      ..registerSingleton<PlaybackPrefs>(PlaybackPrefs())
      ..registerSingleton<DownloadPrefs>(DownloadPrefs())
      ..registerSingleton<TorrentPrefs>(TorrentPrefs())
      ..registerSingleton<ReaderPrefs>(ReaderPrefs())
      ..registerSingleton<DiscordRpc>(DiscordRpc(Dio()))
      ..registerSingleton<MatchStore>(await MatchStore.open());
    activeCubit = ActiveSourceCubit();
    SettingsScreen.debugDesktopWorkspaceOverride = true;
  });

  tearDown(() async {
    SettingsScreen.debugDesktopWorkspaceOverride = null;
    debugDefaultTargetPlatformOverride = null;
    DesktopSettingsRowTargets.debugReset();
    await activeCubit.close();
    await GetIt.instance.reset();
    DesktopShortcuts.debugReset();
    await Hive.close();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  /// Pumps the real Settings screen in the desktop workspace.
  Future<void> pumpSettings(WidgetTester tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => dir.path,
    );
    tester.view.physicalSize = const Size(1366, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final auth = AuthCubit(SupabaseService());
    addTearDown(auth.close);
    GetIt.instance.registerSingleton<AuthCubit>(auth);
    await tester.pumpWidget(
      MultiBlocProvider(
        providers: [
          BlocProvider<AuthCubit>.value(value: auth),
          BlocProvider<ActiveSourceCubit>.value(value: activeCubit),
        ],
        child: MaterialApp(
          theme: buildAppTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const SettingsScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Opens the Interface section from the sidebar.
  Future<void> openInterface(WidgetTester tester) async {
    final item = find.byKey(const ValueKey('desktop-nav-interface'));
    await tester.ensureVisible(item);
    await tester.pumpAndSettle();
    await tester.tap(item);
    await tester.pumpAndSettle();
  }

  /// Runs [body] as the Windows build, clearing the override afterwards.
  void windowsTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await body(tester);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  windowsTest('Windows Interface page has no Batch download style row', (
    tester,
  ) async {
    await pumpSettings(tester);
    await openInterface(tester);
    // The neighbouring Layout row is still there; only this one is gone.
    expect(find.text('Search layout'), findsOneWidget);
    expect(find.text('Batch download style'), findsNothing);
  });

  windowsTest('Windows settings search does not offer it either', (
    tester,
  ) async {
    await pumpSettings(tester);
    await tester.enterText(find.byType(TextField).first, 'batch download');
    await tester.pumpAndSettle();
    expect(find.text('Batch download style'), findsNothing);
  });

  testWidgets('off Windows the row is still listed', (tester) async {
    await pumpSettings(tester);
    await openInterface(tester);
    final row = find.text('Batch download style');
    await tester.scrollUntilVisible(
      row,
      200,
      scrollable: find
          .byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          )
          .last,
    );
    expect(row, findsOneWidget);
  });
}
