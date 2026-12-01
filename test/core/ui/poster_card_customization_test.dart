import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:get_it/get_it.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/models/media_item.dart';
import 'package:watch_app/core/models/provider_info.dart';
import 'package:watch_app/core/playback/playback_prefs.dart';
import 'package:watch_app/core/ui/poster_card.dart';
import 'package:watch_app/core/ui/settings_widgets.dart';
import 'package:watch_app/core/ui/desktop_settings_surface.dart';
import 'package:watch_app/features/settings/poster_card_settings_screen.dart';

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('poster_card_prefs');
    Hive.init(temp.path);
    // Network-image previews need the cache plugin paths in widget tests.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => temp.path,
        );

    await PlaybackPrefs.init();
    GetIt.I.registerSingleton<PlaybackPrefs>(PlaybackPrefs());
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await GetIt.I.reset();
    await Hive.close();
    await temp.delete(recursive: true);
  });

  testWidgets(
    'desktop poster preview uses row width and live independent choices',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await tester.binding.setSurfaceSize(const Size(1366, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            home: PosterCardScope(
              child: const DesktopSettingsScope(
                child: PosterCardSettingsScreen(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final preview = find.byKey(const ValueKey('desktop-poster-preview'));
        expect(tester.getSize(preview).width, 166);
        expect(
          tester.widget<PosterCard>(find.byType(PosterCard)).qualityBadge,
          'HD',
        );
        await tester.runAsync(() async {
          await tester.tap(find.byKey(const ValueKey('Shape-Landscape')));
          await Hive.box(PlaybackPrefs.boxName).flush();
        });
        await tester.pumpAndSettle();
        expect(PlaybackPrefs().posterCardLayout, PosterCardLayout.wide);
        expect(tester.getSize(preview).width, 248);
        final size = find.byKey(const ValueKey('Portrait card size-Large'));
        await tester.ensureVisible(size);
        await tester.runAsync(() async {
          await tester.tap(size);
          await Hive.box(PlaybackPrefs.boxName).flush();
        });
        await tester.pumpAndSettle();
        expect(PlaybackPrefs().posterPortraitSize, PosterCardSize.large);
        expect(PlaybackPrefs().posterLandscapeSize, PosterCardSize.standard);
        expect(tester.getSize(preview).width, 248);
        await tester.ensureVisible(
          find.byKey(const ValueKey('poster-preview-catalogue')),
        );
        await tester.tap(
          find.byKey(const ValueKey('poster-preview-catalogue')),
        );
        await tester.pumpAndSettle();
        final sample = tester.widget<PosterCard>(find.byType(PosterCard));
        expect(sample.scoreBadge, 87);
        expect(sample.qualityBadge, isNull);
        expect(sample.dubBadge, isNull);
        expect(tester.takeException(), isNull);
        // Network-image cache schedules a10s cleanup after its async DB read.
        // Unmount images, let that read settle, then drain the virtual timer.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(seconds: 11));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets('desktop poster choices wrap at narrow enlarged text', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(2)),
            child: DesktopSettingsScope(child: PosterCardSettingsScreen()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final choice = find.byKey(const ValueKey('Title placement-Below image'));
      await tester.ensureVisible(choice);
      await tester.pumpAndSettle();
      expect(choice.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Stremio landscape posters keep the default title below', (
    tester,
  ) async {
    const item = MediaItem(
      id: 's',
      title: 'Addon title',
      url: '',
      sourceId: 'stremio',
      type: ProviderType.movie,
      landscapePoster: 'https://img.example/landscape',
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: SizedBox(
            width: 184,
            height: 160,
            child: PosterCard(
              title: 'Addon title',
              logoItem: item,
              wideOverride: true,
            ),
          ),
        ),
      ),
    );
    final title = find.text('Addon title');
    expect(title, findsOneWidget);
    expect(
      tester.getTopLeft(title).dy,
      greaterThanOrEqualTo(
        tester.getBottomLeft(find.byType(ClipRSuperellipse)).dy,
      ),
    );
  });

  testWidgets(
    'Stremio backdrop adds addon logo while keeping the title below',
    (tester) async {
      await tester.runAsync(
        () => PlaybackPrefs().setPosterCardLayout(PosterCardLayout.wide),
      );
      const item = MediaItem(
        id: 's',
        title: 'Addon title',
        url: '',
        sourceId: 'stremio',
        type: ProviderType.movie,
        banner: 'https://img.example/backdrop',
        titleLogo: 'https://img.example/logo',
      );
      await tester.pumpWidget(
        const MaterialApp(
          home: Center(
            child: SizedBox(
              width: 184,
              height: 160,
              child: PosterCard(
                title: 'Addon title',
                logoItem: item,
                wideOverride: true,
              ),
            ),
          ),
        ),
      );
      expect(
        find.byWidgetPredicate((w) => w is PosterCardTitle && !w.inside),
        findsOneWidget,
      );
      expect(
        tester
            .widgetList<CachedNetworkImage>(find.byType(CachedNetworkImage))
            .map((image) => image.imageUrl),
        contains('https://img.example/logo'),
      );
    },
  );

  testWidgets('Stremio keeps explicit inside and below title choices', (
    tester,
  ) async {
    const item = MediaItem(
      id: 's',
      title: 'Addon title',
      url: '',
      sourceId: 'stremio',
      type: ProviderType.movie,
      banner: 'https://img.example/backdrop',
    );
    for (final placement in [
      PosterTitlePlacement.inside,
      PosterTitlePlacement.below,
    ]) {
      await tester.runAsync(
        () => PlaybackPrefs().setPosterTitlePlacement(placement),
      );
      await tester.pumpWidget(
        const MaterialApp(
          home: Center(
            child: SizedBox(
              width: 184,
              height: 160,
              child: PosterCard(
                title: 'Addon title',
                logoItem: item,
                wideOverride: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Addon title'), findsOneWidget);
      final inside =
          tester.getTopLeft(find.text('Addon title')).dy <
          tester.getBottomLeft(find.byType(ClipRSuperellipse)).dy;
      expect(inside, placement == PosterTitlePlacement.inside);
    }
  });

  testWidgets('failed Stremio landscape image tries backdrop then poster', (
    tester,
  ) async {
    await tester.runAsync(
      () => PlaybackPrefs().setPosterCardLayout(PosterCardLayout.wide),
    );
    const item = MediaItem(
      id: 's',
      title: 'Title',
      url: '',
      sourceId: 'stremio',
      type: ProviderType.movie,
      cover: 'https://img.example/poster',
      banner: 'https://img.example/backdrop',
      landscapePoster: 'https://img.example/wide',
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: SizedBox(
          width: 184,
          height: 160,
          child: PosterCard(title: 'Title', logoItem: item, wideOverride: true),
        ),
      ),
    );
    var image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage),
    );
    expect(image.imageUrl, item.landscapePoster);
    var fallback = image.errorWidget!(
      tester.element(find.byType(CachedNetworkImage)),
      image.imageUrl,
      Exception('404'),
    );
    await tester.pumpWidget(MaterialApp(home: fallback));
    image = tester.widget<CachedNetworkImage>(find.byType(CachedNetworkImage));
    expect(image.imageUrl, item.banner);
    fallback = image.errorWidget!(
      tester.element(find.byType(CachedNetworkImage)),
      image.imageUrl,
      Exception('404'),
    );
    await tester.pumpWidget(MaterialApp(home: fallback));
    image = tester.widget<CachedNetworkImage>(find.byType(CachedNetworkImage));
    expect(image.imageUrl, item.cover);
    fallback = image.errorWidget!(
      tester.element(find.byType(CachedNetworkImage)),
      image.imageUrl,
      Exception('404'),
    );
    expect(fallback, isA<ColoredBox>());
  });

  test(
    'poster geometry preserves default sizes and scales only external titles',
    () {
      expect(posterCellHeight(116), 216);
      expect(posterCellHeight(184, wide: true), 146);
      expect(posterCellHeight(116, textScaler: TextScaler.linear(2)), 250);
      expect(
        posterCellAspect(116, textScaler: TextScaler.linear(2)),
        116 / 250,
      );
      expect(
        posterCellHeight(
          116,
          titleInside: true,
          textScaler: TextScaler.linear(2),
        ),
        posterCellHeight(116, titleInside: true),
      );
    },
  );

  test('poster options preserve the existing look by default', () {
    final prefs = PlaybackPrefs();
    expect(prefs.posterCardLayout, PosterCardLayout.portrait);
    expect(prefs.posterPortraitSize, PosterCardSize.standard);
    expect(prefs.posterLandscapeSize, PosterCardSize.standard);
    expect(prefs.posterTitlePlacement, PosterTitlePlacement.adaptive);
    expect(prefs.posterTitleStyle, PosterTitleStyle.text);
    expect(prefs.posterQualityBadge, isTrue);
    expect(prefs.posterAudioBadge, isTrue);
    expect(prefs.posterScoreBadge, isTrue);
    expect(prefs.posterGenreBadge, isFalse);
    expect(prefs.posterAdultBadge, isFalse);
    expect(prefs.posterProgressBadge, isFalse);
  });

  test('poster options persist and notify visible cards', () async {
    final prefs = PlaybackPrefs();
    final before = PlaybackPrefs.posterRevision.value;

    await prefs.setPosterCardLayout(PosterCardLayout.wide);
    await prefs.setPosterPortraitSize(PosterCardSize.large);
    await prefs.setPosterLandscapeSize(PosterCardSize.small);
    await prefs.setPosterTitlePlacement(PosterTitlePlacement.inside);
    await prefs.setPosterTitleStyle(PosterTitleStyle.artwork);
    await prefs.setPosterGenreBadge(true);

    expect(PlaybackPrefs().posterCardLayout, PosterCardLayout.wide);
    expect(PlaybackPrefs().posterPortraitSize, PosterCardSize.large);
    expect(PlaybackPrefs().posterLandscapeSize, PosterCardSize.small);
    expect(PlaybackPrefs().posterTitlePlacement, PosterTitlePlacement.inside);
    expect(PlaybackPrefs().posterTitleStyle, PosterTitleStyle.artwork);
    expect(PlaybackPrefs().posterGenreBadge, isTrue);
    expect(PlaybackPrefs.posterRevision.value, before + 6);
  });

  test(
    'legacy badge preference remains the default for current badges',
    () async {
      final prefs = PlaybackPrefs();
      await prefs.setQualityBadges(false);

      expect(prefs.posterQualityBadge, isFalse);
      expect(prefs.posterAudioBadge, isFalse);
      expect(prefs.posterScoreBadge, isFalse);
    },
  );

  test('known adult status survives a source repoint', () {
    const item = MediaItem(
      id: '1',
      title: 'Example',
      url: 'url',
      type: ProviderType.anime,
      sourceId: 'a',
      isAdult: true,
    );
    expect(item.copyWith(sourceId: 'b').isAdult, isTrue);
    expect(MediaItem.fromJson(item.toJson()).isAdult, isTrue);
    expect(
      MediaItem.fromJson({...item.toJson()}..remove('isAdult')).isAdult,
      isFalse,
    );
  });

  testWidgets('genre and adult labels sit inside landscape artwork', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await PlaybackPrefs().setPosterCardLayout(PosterCardLayout.wide);
      await PlaybackPrefs().setPosterGenreBadge(true);
      await PlaybackPrefs().setPosterAdultBadge(true);
      await PlaybackPrefs().setPosterProgressBadge(true);
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 184,
            height: 104,
            child: PosterCard(
              title: 'Example',
              genres: ['Action'],
              isAdult: true,
              progressBadge: 'EP 4/12',
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final artwork = find.byType(ClipRSuperellipse);
    final artworkRect = tester.getRect(artwork);
    final actionRect = tester.getRect(find.text('Action'));
    final adultRect = tester.getRect(find.text('18+'));
    expect(
      find.descendant(of: artwork, matching: find.text('Action')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: artwork, matching: find.text('18+')),
      findsOneWidget,
    );
    expect(find.text('EP 4/12'), findsOneWidget);
    expect(actionRect.right, lessThan(adultRect.left));
    expect(adultRect.right, lessThan(artworkRect.right));
    expect(adultRect.bottom, greaterThan(artworkRect.bottom - 16));
  });

  testWidgets('portrait art hides genre but can still show adult rating', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await PlaybackPrefs().setPosterCardLayout(PosterCardLayout.portrait);
      await PlaybackPrefs().setPosterGenreBadge(true);
      await PlaybackPrefs().setPosterAdultBadge(true);
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 116,
            height: 174,
            child: PosterCard(
              title: 'Example',
              genres: ['Action'],
              isAdult: true,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final artwork = find.byType(ClipRSuperellipse);
    expect(
      find.descendant(of: artwork, matching: find.text('Action')),
      findsNothing,
    );
    expect(
      find.descendant(of: artwork, matching: find.text('18+')),
      findsOneWidget,
    );
  });

  testWidgets('genre setting is disabled for portrait and enabled for wide', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: PosterCardSettingsScreen()),
    );
    await tester.scrollUntilVisible(
      find.text('Genre'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    var genreTile = find.ancestor(
      of: find.text('Genre'),
      matching: find.byType(SettingsTile),
    );
    var genreSwitch = find.descendant(
      of: genreTile,
      matching: find.byType(Switch),
    );
    expect(tester.widget<Switch>(genreSwitch).onChanged, isNull);

    await tester.runAsync(
      () => PlaybackPrefs().setPosterCardLayout(PosterCardLayout.wide),
    );
    await tester.pumpWidget(
      const MaterialApp(home: PosterCardSettingsScreen()),
    );
    await tester.scrollUntilVisible(
      find.text('Genre'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    genreTile = find.ancestor(
      of: find.text('Genre'),
      matching: find.byType(SettingsTile),
    );
    genreSwitch = find.descendant(of: genreTile, matching: find.byType(Switch));
    expect(tester.widget<Switch>(genreSwitch).onChanged, isNotNull);
  });

  testWidgets('wide cards use backdrops and crop fallback posters', (
    tester,
  ) async {
    await tester.runAsync(
      () => PlaybackPrefs().setPosterCardLayout(PosterCardLayout.wide),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: PosterCardScope(
          child: Scaffold(
            body: SizedBox(
              width: 184,
              height: 146,
              child: const PosterCard(
                title: 'Backdrop',
                imageUrl: 'https://example.com/poster.jpg',
                wideImageUrl: 'https://example.com/backdrop.jpg',
              ),
            ),
          ),
        ),
      ),
    );
    var image = tester.widget<CachedNetworkImage>(
      find.byType(CachedNetworkImage),
    );
    expect(image.imageUrl, 'https://example.com/backdrop.jpg');
    expect(image.fit, BoxFit.cover);

    await tester.pumpWidget(
      MaterialApp(
        home: PosterCardScope(
          child: Scaffold(
            body: SizedBox(
              width: 184,
              height: 146,
              child: const PosterCard(
                title: 'Fallback',
                imageUrl: 'https://example.com/poster.jpg',
              ),
            ),
          ),
        ),
      ),
    );
    image = tester.widget<CachedNetworkImage>(find.byType(CachedNetworkImage));
    expect(image.imageUrl, 'https://example.com/poster.jpg');
    expect(image.fit, BoxFit.cover);
  });

  testWidgets('below placement keeps landscape title outside the image', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await PlaybackPrefs().setPosterCardLayout(PosterCardLayout.wide);
      await PlaybackPrefs().setPosterTitlePlacement(PosterTitlePlacement.below);
    });
    final height = posterCellHeight(184, wide: true);
    await tester.pumpWidget(
      MaterialApp(
        home: PosterCardScope(
          child: Scaffold(
            body: SizedBox(
              width: 184,
              height: height,
              child: const PosterCard(title: 'Outside title'),
            ),
          ),
        ),
      ),
    );

    expect(
      find.descendant(
        of: find.byType(ClipRSuperellipse),
        matching: find.text('Outside title'),
      ),
      findsNothing,
    );
    expect(
      tester.getRect(find.text('Outside title')).top -
          tester.getRect(find.byType(ClipRSuperellipse)).bottom,
      closeTo(8, 0.5),
    );
    expect(posterCellAspect(184, wide: true), lessThan(16 / 9));
  });

  testWidgets('default portrait title remains below the art', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 116,
            height: 216,
            child: PosterCard(title: 'Portrait title'),
          ),
        ),
      ),
    );

    expect(find.text('Portrait title'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ClipRSuperellipse),
        matching: find.text('Portrait title'),
      ),
      findsNothing,
    );
  });

  testWidgets('inside title placement also applies to portrait posters', (
    tester,
  ) async {
    await tester.runAsync(
      () =>
          PlaybackPrefs().setPosterTitlePlacement(PosterTitlePlacement.inside),
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 116,
            height: 174,
            child: PosterCard(title: 'Portrait title'),
          ),
        ),
      ),
    );

    expect(
      find.descendant(
        of: find.byType(ClipRSuperellipse),
        matching: find.text('Portrait title'),
      ),
      findsOneWidget,
    );
    expect(posterCellAspect(116, titleInside: true), closeTo(2 / 3, 0.001));
  });

  testWidgets('Interface exposes independent portrait and landscape sizes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: PosterCardScope(child: const PosterCardSettingsScreen()),
      ),
    );

    expect(find.text('Portrait card size'), findsOneWidget);
    expect(find.text('Landscape card size'), findsOneWidget);
    expect(find.text('Small'), findsNWidgets(2));
    expect(find.text('Default'), findsNWidgets(2));
    expect(find.text('Large'), findsNWidgets(2));
    final controls = tester
        .widgetList<SegmentedButton<PosterCardSize>>(
          find.byType(SegmentedButton<PosterCardSize>),
        )
        .toList();
    expect(controls, hasLength(2));
    expect(
      controls.every((control) => control.onSelectionChanged != null),
      isTrue,
    );

    expect(controls.map((control) => control.selected), [
      {PosterCardSize.standard},
      {PosterCardSize.standard},
    ]);
  });

  testWidgets('Interface exposes poster controls', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PosterCardScope(child: const PosterCardSettingsScreen()),
      ),
    );
    await tester.scrollUntilVisible(
      find.text('Landscape'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Poster cards'), findsOneWidget);
    expect(find.text('Landscape'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Title placement'),
      160,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Title placement'), findsOneWidget);
    expect(find.text('Title artwork'), findsOneWidget);
  });
  testWidgets(
    'Windows browse grids stay compact at every tested window width and card size',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        for (final layout in PosterCardLayout.values) {
          for (final size in PosterCardSize.values) {
            await tester.runAsync(() async {
              await PlaybackPrefs().setPosterCardLayout(layout);
              await PlaybackPrefs().setPosterPortraitSize(size);
              await PlaybackPrefs().setPosterLandscapeSize(size);
            });
            for (final width in [480.0, 800.0, 1266.0, 1920.0, 2560.0]) {
              tester.view.physicalSize = Size(width, 900);
              tester.view.devicePixelRatio = 1;
              late double cellWidth;
              late double rowWidth;
              await tester.pumpWidget(
                MaterialApp(
                  home: Builder(
                    builder: (context) {
                      cellWidth = posterGridCellWidth(context);
                      rowWidth = posterRowWidth(context);
                      return const SizedBox();
                    },
                  ),
                ),
              );
              expect(
                cellWidth,
                lessThanOrEqualTo(rowWidth + 0.1),
                reason: '$layout $size $width',
              );
              expect(cellWidth, greaterThan(60));
            }
          }
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    },
  );

  group('Windows poster card menu', () {
    // The Windows card is DesktopMediaCard (see desktopPosterCard): right-
    // click opens the card menu, a long press does nothing.
    testWidgets('right-click opens the menu and long press does not', (
      tester,
    ) async {
      var menus = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 180,
                height: 330,
                child: PosterCard(
                  title: 'Menu title',
                  onTap: () {},
                  onLongPress: () => menus++,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final card = find.byType(PosterCard);

      await tester.tap(card, buttons: kSecondaryButton);
      await tester.pump(const Duration(milliseconds: 600));
      expect(menus, 1);

      await tester.longPress(card);
      await tester.pump(const Duration(milliseconds: 600));
      expect(menus, 1);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  });
}
