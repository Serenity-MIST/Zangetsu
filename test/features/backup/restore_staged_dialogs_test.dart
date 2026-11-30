// Windows restore dialogs: the Appearance choice and device line in the
// preview, and the source install progress dialog with Cancel.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/backup/source_install_runner.dart';
import 'package:watch_app/features/backup/restore_preview_dialog.dart';
import 'package:watch_app/features/backup/source_install_progress_dialog.dart';

/// A backup with a settings part, made on [device] (none when null).
Map<String, dynamic> _backup(String? device) => {
  'app': 'zangetsu',
  'version': 1,
  'createdAt': '2026-11-20T10:00:00.000Z',
  'device': ?device,
  'bundles': {
    'settings': {'playback_prefs': {}},
  },
};

/// A widget test run as the Windows app; the platform override is reset at
/// the end of the body, before the binding checks its debug variables.
void testWindowsWidgets(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await body(tester);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

void main() {
  /// Opens the preview for [payload]; returns a getter for its result.
  Future<RestoreChoice? Function()> openPreview(
    WidgetTester tester,
    Map<String, dynamic> payload,
  ) async {
    RestoreChoice? result;
    // A desktop-sized window so the whole preview fits without scrolling.
    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showRestorePreview(
              context,
              payload: payload,
              sourceLabel: 'Your cloud backup',
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return () => result;
  }

  bool? appearanceValue(WidgetTester tester) => tester
      .widget<Checkbox>(
        find.byKey(const ValueKey('restore-preview-appearance')),
      )
      .value;

  testWindowsWidgets('a phone backup starts with Appearance off', (
    tester,
  ) async {
    final result = await openPreview(tester, _backup(null));
    expect(find.textContaining('Made on a phone or TV'), findsOneWidget);
    expect(appearanceValue(tester), isFalse);
    await tester.tap(find.byKey(const ValueKey('restore-preview-confirm')));
    await tester.pumpAndSettle();
    expect(result()!.includeAppearance, isFalse);
  });

  testWindowsWidgets(
    'a PC backup starts with Appearance on and can turn it off',
    (tester) async {
      final result = await openPreview(tester, _backup('windows'));
      expect(find.text('Made on a Windows PC'), findsOneWidget);
      expect(appearanceValue(tester), isTrue);
      await tester.tap(
        find.byKey(const ValueKey('restore-preview-appearance')),
      );
      await tester.pump();
      expect(appearanceValue(tester), isFalse);
      await tester.tap(find.byKey(const ValueKey('restore-preview-confirm')));
      await tester.pumpAndSettle();
      expect(result()!.includeAppearance, isFalse);
    },
  );

  testWindowsWidgets('unticking App settings disables Appearance', (
    tester,
  ) async {
    await openPreview(tester, _backup('windows'));
    await tester.tap(find.byKey(const ValueKey('restore-preview-settings')));
    await tester.pump();
    expect(appearanceValue(tester), isFalse);
    expect(
      tester
          .widget<Checkbox>(
            find.byKey(const ValueKey('restore-preview-appearance')),
          )
          .onChanged,
      isNull,
    );
  });

  testWindowsWidgets(
    'progress dialog shows N of M and Cancel stops the queue',
    (tester) async {
      final hang = Completer<bool>();
      SourceInstallSummary? summary;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => summary = await showSourceInstallProgress(
                context,
                plan: (_) async => SourceInstallPlan(
                  tasks: [
                    SourceInstallTask(
                      kind: SourceInstallKind.aniyomi,
                      name: 'Anikoto',
                      failureLabel: 'Aniyomi extension: Anikoto',
                      run: () => hang.future,
                    ),
                    SourceInstallTask(
                      kind: SourceInstallKind.aniyomi,
                      name: 'Second',
                      failureLabel: 'Aniyomi extension: Second',
                      run: () async => true,
                    ),
                  ],
                  failures: const ['Aniyomi extension: p.ghost'],
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Installing sources: 1 of 2 - Anikoto'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('source-install-cancel')));
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('Installing sources'), findsNothing);
      expect(summary!.cancelled, isTrue);
      expect(summary!.installed, 0);
      expect(summary!.failures, [
        'Aniyomi extension: p.ghost',
        'Aniyomi extension: Anikoto (cancelled)',
        'Aniyomi extension: Second (cancelled)',
      ]);
    },
  );

  testWindowsWidgets('Cancel during the source lookup closes at once', (
    tester,
  ) async {
    // A lookup that never ends on its own, like several dead repos.
    final lookup = Completer<SourceInstallPlan>();
    SourceInstallCancel? given;
    SourceInstallSummary? summary;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => summary = await showSourceInstallProgress(
              context,
              plan: (cancel) {
                given = cancel;
                return lookup.future;
              },
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Looking up your sources...'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('source-install-cancel')));
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('Installing sources'), findsNothing);
    expect(given!.isCancelled, isTrue); // the lookup is told to stop too
    expect(summary!.cancelled, isTrue);
    expect(summary!.total, 0);
    expect(summary!.failures, ['Sources from the backup (cancelled)']);
  });

  test('installSummaryText says when the user cancelled', () {
    expect(
      installSummaryText(
        const SourceInstallSummary(
          total: 32,
          installed: 7,
          failures: [],
          cancelled: true,
        ),
      ),
      'Installed 7 of 32 sources before you cancelled.',
    );
  });
}
