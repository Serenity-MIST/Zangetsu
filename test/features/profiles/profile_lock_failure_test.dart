import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:watch_app/core/di/injector.dart';
import 'package:watch_app/core/profiles/profile_lock_store.dart';
import 'package:watch_app/core/profiles/profile_lock_remote.dart';
import 'package:watch_app/core/profiles/profile_shell_scope.dart';
import 'package:watch_app/core/profiles/viewer_profile.dart';
import 'package:watch_app/features/profiles/profile_launch_gate.dart';
import 'package:watch_app/features/profiles/profile_lock_gate.dart';

class _Profiles extends ViewerProfileStore {
  String owner = 'account-a';
  @override
  String get ownerKey => owner;
  _Profiles() {
    active.value = const ViewerProfile(id: 'locked', name: 'Locked');
  }

  @override
  bool get askOnLaunch => false;
}

class _Locks extends ProfileLockStore {
  Future<bool> lookup = Future.value(false);
  int writes = 0;
  int checks = 0;
  bool bioAvailable = false;
  bool bioEnabled = false;
  int enrollments = 0;
  int removals = 0;
  int? knownPinLength;
  String currentPinValue = '1234';
  bool removedRemotely = false;

  @override
  Future<int?> pinLength(String profileId) async => knownPinLength;

  @override
  Future<bool> isLocked(String id) {
    checks++;
    return lookup;
  }

  @override
  Future<bool> get canUseBiometrics async => bioAvailable;

  @override
  Future<bool> biometricEnabled(String id) async => bioEnabled;

  @override
  Future<void> setBiometricEnabled(
    String id,
    bool enabled, {
    String? pin,
  }) async {
    if (enabled && pin != '1234') {
      throw const ProfileLockException('verification_failed');
    }
    enrollments++;
    bioEnabled = enabled;
  }

  @override
  Future<bool> verify(String id, String pin, {String? localPin}) async {
    if (removedRemotely) throw const ProfileLockException('not_locked');
    return pin == currentPinValue;
  }

  @override
  Future<void> clear(String profileId, {String? pin}) async {
    if (pin != '1234') throw const ProfileLockException('verification_failed');
    removals++;
  }

  @override
  Future<bool> setPin(String id, String pin, {String? currentPin}) async {
    if (await lookup && currentPin != currentPinValue) {
      throw const ProfileLockException('verification_failed');
    }
    writes++;
    markUnlocked(id);
    return true;
  }
}

Widget _launchApp() => MaterialApp(
  home: ProfileLaunchGate(
    child: Builder(
      builder: (context) => Text(
        ProfileShellScope.shouldDeferContent(context)
            ? 'Blocked'
            : 'Private content',
      ),
    ),
  ),
);

Future<void> _openSetup(
  WidgetTester tester,
  _Locks locks, {
  bool edit = true,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => manageProfilePin(
              context,
              profileId: 'locked',
              profileName: 'Locked',
              locks: locks,
            ),
            child: const Text('Edit PIN'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Edit PIN'));
  await tester.pumpAndSettle();
  if (edit &&
      find.byKey(const ValueKey('profile-change-pin')).evaluate().isNotEmpty) {
    await tester.tap(find.byKey(const ValueKey('profile-change-pin')));
    await tester.pumpAndSettle();
  }
}

Future<void> _enterPin(WidgetTester tester, String pin) async {
  for (final digit in pin.split('')) {
    await tester.tap(
      find.byKey(ValueKey('profile-pin-key-$digit')).hitTestable(),
    );
    await tester.pump();
  }
}

Future<void> _continue(WidgetTester tester) async {
  await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
  await tester.pumpAndSettle();
}

void main() {
  late _Locks locks;
  setUp(() async {
    await sl.reset();
    locks = _Locks();
    sl.registerSingleton<ViewerProfileStore>(_Profiles());
    sl.registerSingleton<ProfileLockStore>(locks);
  });
  tearDown(() => sl.reset());

  testWidgets(
    'unapproved in-session profile switch blocks content immediately',
    (tester) async {
      locks.lookup = Future.value(false);
      await tester.pumpWidget(_launchApp());
      await tester.pumpAndSettle();
      expect(find.text('Private content'), findsOneWidget);
      final pending = Completer<bool>();
      locks.lookup = pending.future;
      sl<ViewerProfileStore>().active.value = const ViewerProfile(
        id: 'default',
        name: 'Home',
      );
      await tester.pump();
      expect(find.text('Private content'), findsNothing);
      pending.completeError(StateError('offline'));
      await tester.pumpAndSettle();
      expect(find.text('Retry'), findsOneWidget);
    },
  );

  testWidgets('account change rechecks the same active profile id', (
    tester,
  ) async {
    locks.lookup = Future.value(false);
    await tester.pumpWidget(_launchApp());
    await tester.pumpAndSettle();
    final profiles = sl<ViewerProfileStore>() as _Profiles;
    final pending = Completer<bool>();
    locks.lookup = pending.future;
    profiles.owner = 'account-b';
    profiles.active.value = const ViewerProfile(
      id: 'locked',
      name: 'Other account',
    );
    await tester.pump();
    expect(find.text('Private content'), findsNothing);
    pending.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets(
    'metadata edits and already-approved switches do not reopen the gate',
    (tester) async {
      locks.lookup = Future.value(false);
      await tester.pumpWidget(_launchApp());
      await tester.pumpAndSettle();
      final checks = locks.checks;
      final profiles = sl<ViewerProfileStore>();
      profiles.active.value = const ViewerProfile(
        id: 'locked',
        name: 'Renamed',
      );
      await tester.pumpAndSettle();
      expect(locks.checks, checks);
      locks.approveSwitch('next');
      profiles.active.value = const ViewerProfile(id: 'next', name: 'Next');
      await tester.pumpAndSettle();
      expect(find.text('Private content'), findsOneWidget);
      expect(locks.checks, checks);
      expect(locks.consumeSwitchApproval('next'), isFalse);
    },
  );

  testWidgets('startup hides content until the lock check completes', (
    tester,
  ) async {
    final pending = Completer<bool>();
    locks.lookup = pending.future;
    await tester.pumpWidget(_launchApp());
    expect(find.text('Private content'), findsNothing);
    pending.complete(false);
    await tester.pumpAndSettle();
    expect(find.text('Private content'), findsOneWidget);
  });

  testWidgets('startup storage failure blocks content and supports retry', (
    tester,
  ) async {
    final pending = Completer<bool>();
    locks.lookup = pending.future;
    await tester.pumpWidget(_launchApp());
    pending.completeError(StateError('Storage unavailable'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Private content'), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    locks.lookup = Future.value(false);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Private content'), findsOneWidget);
  });

  testWidgets('switch gate denies access when storage cannot be read', (
    tester,
  ) async {
    final pending = Completer<bool>();
    locks.lookup = pending.future;
    bool? allowed;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                allowed = await ensureProfileUnlocked(
                  context,
                  sl<ViewerProfileStore>().activeProfile,
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    pending.completeError(StateError('Storage unavailable'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(allowed, isFalse);
  });

}
