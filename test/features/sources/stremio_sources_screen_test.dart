import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/stremio/stremio_manager.dart';
import 'package:watch_app/core/stremio/stremio_sync.dart';
import 'package:watch_app/features/sources/stremio_sources_screen.dart';
import 'package:watch_app/l10n/app_localizations.dart';
import 'package:zangetsu_source_bridge/stremio.dart';

class _FakeSync extends ChangeNotifier implements StremioSync {
  @override
  String? lastError = 'Sync needs a retry';
  @override
  Future<void> refresh({Duration maxAge = Duration.zero}) async {
    lastError = null;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSecrets implements StremioSecretStore {
  @override
  Future<void> delete(String key) async {}

  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String value) async {}
}

StremioInstallation _installation({
  String id = 'stremio_1',
  bool streamOnly = false,
  bool enabled = true,
  int revision = 0,
}) {
  return StremioInstallation(
    id: id,
    name: streamOnly ? 'Streams Only' : 'Test Addon',
    version: '1.0.0',
    manifestId: 'org.test.addon',
    types: const ['movie'],
    idPrefixes: streamOnly ? const ['tt'] : const [],
    resources: streamOnly
        ? const [StremioResourceDescriptor(name: 'stream')]
        : const [
            StremioResourceDescriptor(name: 'catalog'),
            StremioResourceDescriptor(name: 'meta'),
            StremioResourceDescriptor(name: 'stream'),
            StremioResourceDescriptor(name: 'subtitles'),
          ],
    catalogs: streamOnly
        ? const []
        : const [StremioCatalog(type: 'movie', id: 'top', name: 'Top')],
    enabled: enabled,
    revision: revision,
    createdAt: 1,
    urlDigest: 'digest',
  );
}

class _FakeManager extends StremioManager {
  _FakeManager()
    : super(
        client: StremioClient(
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        ),
        secrets: _FakeSecrets(),
      );

  final List<StremioInstallation> _items = [];
  final moves = <(String, int)>[];
  Completer<void>? moveGate;

  @override
  Future<void> move(String id, int delta) async {
    moves.add((id, delta));
    await moveGate?.future;
    final index = _items.indexWhere((item) => item.id == id);
    final item = _items.removeAt(index);
    _items.insert(index + delta, item);
    notifyListeners();
  }

  @override
  List<StremioInstallation> get installations =>
      List<StremioInstallation>.unmodifiable(_items);

  @override
  StremioInstallation? byId(String id) {
    for (final item in _items) {
      if (item.id == id) return item;
    }
    return null;
  }

  @override
  Future<StremioInstallation> install(String rawUrl) async {
    if (rawUrl.contains('bad')) {
      throw const StremioInstallException('Addon request failed');
    }
    if (_items.any((i) => i.name == 'Test Addon')) {
      throw const StremioInstallException('addon is already installed');
    }
    final item = _installation(streamOnly: rawUrl.contains('streams'));
    _items.add(item);
    notifyListeners();
    return item;
  }

  @override
  Future<void> setEnabled(String id, bool enabled) async {
    final index = _items.indexWhere((i) => i.id == id);
    _items[index] = _items[index].copyWith(
      enabled: enabled,
      revision: _items[index].revision + 1,
    );
    notifyListeners();
  }

  @override
  Future<StremioInstallation> configure(String id, String rawUrl) async {
    final index = _items.indexWhere((i) => i.id == id);
    _items[index] = _items[index].copyWith(
      revision: _items[index].revision + 1,
    );
    notifyListeners();
    return _items[index];
  }

  @override
  Future<void> setCatalogVisible(
    String id,
    String type,
    String catalogId,
    bool visible,
  ) async {
    final index = _items.indexWhere((item) => item.id == id);
    _items[index] = _items[index].copyWith(
      hiddenCatalogs: visible
          ? []
          : [
              jsonEncode([type, catalogId]),
            ],
    );
    notifyListeners();
  }

  @override
  Future<void> remove(String id) async {
    _items.removeWhere((i) => i.id == id);
    notifyListeners();
  }

  @override
  Future<Uri?> baseUri(String id) async => Uri.parse('https://addon.example');
}

void main() {
  late _FakeManager manager;

  setUp(() {
    manager = _FakeManager();
    sl.registerSingleton<StremioManager>(manager);
  });

  tearDown(() => sl.reset());

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: StremioSourcesScreen()));
    await tester.pump();
  }

  testWidgets('a pending addon sync is visible and can be retried', (
    tester,
  ) async {
    final sync = _FakeSync();
    sl.registerSingleton<StremioSync>(sync);
    addTearDown(sync.dispose);
    await tester.pumpWidget(const MaterialApp(home: StremioSourcesScreen()));
    await tester.pump();
    expect(find.text('Addon sync pending'), findsOneWidget);
    await tester.tap(find.text('Retry sync'));
    await tester.pump();
    expect(find.text('Addon sync pending'), findsNothing);
  });

  Future<void> addUrl(WidgetTester tester, String url) async {
    await tester.ensureVisible(find.byType(TextField));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), url);
    await tester.pump();
    await tester.ensureVisible(find.text('Install Addon'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Install Addon'));
    tester.testTextInput.hide();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tester.pumpAndSettle();
  }

  testWidgets('shows overview and disables install for an empty URL', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('Stremio Addons'), findsOneWidget);
    expect(find.text('Overview'), findsOneWidget);
    expect(find.text('Installed Addons'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Install Addon'),
          )
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextField), '   ');
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Install Addon'),
          )
          .onPressed,
      isNull,
    );
  });

  testWidgets('rounded text-only tabs preserve addon filtering', (
    tester,
  ) async {
    manager._items.add(_installation(streamOnly: true));
    await pump(tester);
    final allTab = tester.widget<ChoiceChip>(
      find.widgetWithText(ChoiceChip, 'All'),
    );
    expect(allTab.showCheckmark, isFalse);
    expect(allTab.shape, isA<StadiumBorder>());
    expect(allTab.selected, isTrue);

    final catalogues = find.widgetWithText(ChoiceChip, 'Catalogues');
    await tester.ensureVisible(catalogues);
    await tester.pumpAndSettle();
    await tester.tap(catalogues);
    await tester.pumpAndSettle();
    expect(find.text('Streams Only'), findsNothing);
    expect(tester.widget<ChoiceChip>(catalogues).selected, isTrue);
    expect(manager.installations, hasLength(1));

    final streams = find.widgetWithText(ChoiceChip, 'Streams');
    await tester.ensureVisible(streams);
    await tester.pumpAndSettle();
    await tester.tap(streams);
    await tester.pumpAndSettle();
    expect(find.text('Streams Only'), findsOneWidget);
    expect(tester.widget<ChoiceChip>(streams).selected, isTrue);
  });

  testWidgets('installs, enables, configures and removes an addon', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('No addons yet. Add an addon to get started.'), findsOne);

    await addUrl(tester, 'https://addon.example/manifest.json');
    expect(find.text('Test Addon'), findsOne);
    expect(find.text('1 catalogue · streams · metadata · subtitles'), findsOne);
    final installation = manager.installations.single;

    await tester.ensureVisible(find.byType(Switch));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch));
    await tester.pump(const Duration(milliseconds: 300));
    expect(manager.byId(installation.id)!.enabled, isFalse);

    await tester.ensureVisible(find.byTooltip('Update URL'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Update URL'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byType(TextField).last, 'https://b.example');
    await tester.tap(find.text('Save'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(manager.byId(installation.id)!.revision, 2);

    await tester.ensureVisible(find.byTooltip('Remove'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Remove'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(manager.installations, isEmpty);
    expect(find.text('Test Addon'), findsNothing);
  });

  testWidgets('Home rows can be hidden without disabling the addon', (
    tester,
  ) async {
    await pump(tester);
    await addUrl(tester, 'https://addon.example');
    await tester.ensureVisible(find.text('Home rows'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Home rows'));
    await tester.pumpAndSettle();
    final row = find.widgetWithText(SwitchListTile, 'Top · Movies');
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(
      manager.installations.single.isCatalogVisible('movie', 'top'),
      isFalse,
    );
    expect(manager.installations.single.enabled, isTrue);
  });

  testWidgets('repeat add is rejected without a second row', (tester) async {
    await pump(tester);
    await addUrl(tester, 'https://addon.example/manifest.json');
    await tester.pump(const Duration(seconds: 5));
    await addUrl(tester, 'https://addon.example/manifest.json');

    expect(manager.installations, hasLength(1));
    expect(find.text('addon is already installed'), findsOne);
    expect(find.text('Test Addon'), findsOne);
  });

  testWidgets('a failed manifest shows an error and adds nothing', (
    tester,
  ) async {
    await pump(tester);
    await addUrl(tester, 'https://bad.example/manifest.json');

    expect(manager.installations, isEmpty);
    expect(find.text('Addon request failed'), findsOne);
  });

  testWidgets('stream-only addon explains it needs a catalogue addon', (
    tester,
  ) async {
    await pump(tester);
    await addUrl(tester, 'https://addon.example/streams');

    expect(find.text('Streams Only'), findsOne);
    expect(find.textContaining('add a catalogue addon to browse'), findsOne);
  });

  // Windows: the addon card's hover outline must sit exactly on the card
  // (same bounds, same rounded corners), not shifted down by the card gap.
  testWidgets(
    'Windows addon card hover outline matches the card bounds and shape',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await manager.install('https://addon.example/manifest.json');
      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: StremioSourcesScreen(),
        ),
      );
      await tester.pumpAndSettle();

      final highlight = find.byKey(
        const ValueKey('desktop-source-row-card-highlight'),
      );
      expect(highlight, findsOne);
      final card = find.descendant(of: highlight, matching: find.byType(Card));
      expect(card, findsOne);

      // Hover the card so the outline is drawn.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(card));
      await tester.pumpAndSettle();

      // Same rectangle: the gap under the card is no longer inside the
      // highlighted area.
      expect(tester.getRect(highlight), tester.getRect(card));
      final box = tester.widget<AnimatedContainer>(highlight);
      final decoration = box.foregroundDecoration! as BoxDecoration;
      final cardShape =
          tester.widget<Card>(card).shape! as RoundedRectangleBorder;
      // Same corner radius as the card, and the outline is visible.
      expect(decoration.borderRadius, cardShape.borderRadius);
      expect(decoration.border, isNotNull);
      expect(
        (decoration.border! as Border).top.color,
        isNot(Colors.transparent),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
