// Windows staged restore in BackupService: the device field on new backups,
// installs deferred to a second step, and device-only settings left out.
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/backup/backup_payload.dart';
import 'package:watch_app/core/backup/backup_service.dart';
import 'package:watch_app/core/backup/library_backup.dart';
import 'package:watch_app/core/backup/settings_backup.dart';
import 'package:watch_app/core/backup/sources_backup.dart';

/// Records which sources path ran; [merge] must not run in a staged restore.
class _Sources implements SourcesBackup {
  _Sources([this.order]);

  /// Shared log of which bundle step ran, in order.
  final List<String>? order;
  bool mergeCalled = false;
  bool quickCalled = false;
  Map<String, dynamic>? planned;
  SourceInstallCancel? plannedCancel;

  @override
  Map<String, dynamic> build() => {'jsRepoUrls': <String>[]};

  @override
  Future<List<String>> merge(Map<String, dynamic> data) async {
    mergeCalled = true;
    return const [];
  }

  @override
  Future<List<String>> mergeWithoutInstalls(
    Map<String, dynamic> data, {
    Duration stepTimeout = const Duration(seconds: 30),
  }) async {
    order?.add('sources');
    quickCalled = true;
    return const ['Provider: broken'];
  }

  @override
  Future<SourceInstallPlan> planInstalls(
    Map<String, dynamic> data, {
    Duration lookupTimeout = const Duration(seconds: 30),
    SourceInstallCancel? cancel,
  }) async {
    planned = data;
    plannedCancel = cancel;
    return const SourceInstallPlan(tasks: [], failures: []);
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Library codec that does nothing but log that it ran.
class _Library implements LibraryBackup {
  _Library([this.order]);

  /// Shared log of which bundle step ran, in order.
  final List<String>? order;

  @override
  Map<String, dynamic> build() => const {};

  @override
  Future<void> merge(Map<String, dynamic> data) async => order?.add('library');

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

/// Settings codec that records what it was asked to merge.
class _Settings implements SettingsBackup {
  _Settings([this.order]);

  /// Shared log of which bundle step ran, in order.
  final List<String>? order;
  Map<String, dynamic>? merged;

  @override
  Map<String, dynamic> build() => const {};

  @override
  Future<void> merge(Map<String, dynamic> data) async {
    order?.add('settings');
    merged = data;
  }

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('a Windows backup records its device type', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final service = BackupService(_Sources(), _Library(), _Settings());
    expect(service.build({BackupBundle.library})['device'], 'windows');
  });

  test('phone and TV backups keep the upstream shape (no device)', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final service = BackupService(_Sources(), _Library(), _Settings());
    expect(
      service.build({BackupBundle.library}).containsKey('device'),
      isFalse,
    );
  });

  final payload = <String, dynamic>{
    'app': 'zangetsu',
    'version': 1,
    'bundles': {
      'sources': {
        'aniyomiPkgs': ['p.anikoto'],
      },
      'settings': {
        'theme_prefs': {'accent': 3},
        'playback_prefs': {
          'defaultSpeed': 1.25,
          'externalPlayerPackage': 'zangetsu.android.player',
        },
      },
    },
  };

  test('restoreStaged defers installs and skips appearance when off', () async {
    final sources = _Sources();
    final settings = _Settings();
    final service = BackupService(sources, _Library(), settings);
    final report = await service.restoreStaged(payload, {
      BackupBundle.sources,
      BackupBundle.settings,
    }, includeAppearance: false);
    expect(sources.quickCalled, isTrue);
    expect(sources.mergeCalled, isFalse);
    expect(report.failures, ['Provider: broken']);
    expect(report.deferredSources, {
      'aniyomiPkgs': ['p.anikoto'],
    });
    expect(settings.merged, {
      'playback_prefs': {'defaultSpeed': 1.25},
    });

    final cancel = SourceInstallCancel();
    await service.planSourceInstalls(report.deferredSources!, cancel: cancel);
    expect(sources.planned, report.deferredSources);
    expect(sources.plannedCancel, same(cancel));
  });

  test('restoreStaged runs library and settings before sources', () async {
    final order = <String>[];
    final service = BackupService(
      _Sources(order),
      _Library(order),
      _Settings(order),
    );
    final withLibrary = <String, dynamic>{
      ...payload,
      'bundles': {
        ...(payload['bundles'] as Map),
        'library': <String, dynamic>{},
      },
    };
    // Sources first in the set, the way the restore preview ticks them.
    await service.restoreStaged(withLibrary, {
      BackupBundle.sources,
      BackupBundle.library,
      BackupBundle.settings,
    }, includeAppearance: false);
    expect(order, ['library', 'settings', 'sources']);
  });

  test(
    'restoreStaged with appearance on still drops phone-only settings',
    () async {
      final settings = _Settings();
      final service = BackupService(_Sources(), _Library(), settings);
      final report = await service.restoreStaged(payload, {
        BackupBundle.settings,
      }, includeAppearance: true);
      expect(report.deferredSources, isNull);
      expect(settings.merged, {
        'theme_prefs': {'accent': 3},
        'playback_prefs': {'defaultSpeed': 1.25},
      });
    },
  );
}
