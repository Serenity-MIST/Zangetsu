import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:hive/hive.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/core/desktop/desktop_history_opener.dart';
import 'package:watch_app/core/desktop/desktop_settings_opener.dart';
import 'package:watch_app/core/profiles/viewer_profile.dart';
import 'package:watch_app/core/supabase/auth_user.dart';
import 'package:watch_app/core/theme/app_colors.dart';
import 'package:watch_app/features/auth/auth_cubit.dart';
import 'package:watch_app/features/profiles/viewer_profile_home_screen.dart';
import 'package:watch_app/features/profiles/viewer_profiles_screen.dart'
    show ProfilePickerRoute;

void main() {
  late Directory directory;
  late _TestViewerProfileStore profiles;
  late _TestAuthCubit auth;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('profile_home');
    Hive.init(directory.path);
    await ViewerProfileStore.init();
    profiles = _TestViewerProfileStore();
    await profiles.loadForUser();
    auth = _TestAuthCubit();
    await GetIt.instance.reset();
    GetIt.instance
      ..registerSingleton<AppMode>(const AppMode(isTv: false))
      ..registerSingleton<ViewerProfileStore>(profiles)
      ..registerSingleton<AuthCubit>(auth);
  });

  tearDown(() async {
    await auth.close();
    await GetIt.instance.reset();
    await Hive.deleteFromDisk();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  testWidgets('shows the active profile and actions', (tester) async {
    await tester.pumpWidget(_app(auth));

    final bioPlaceholder = tester.widget<Text>(find.text('Add a bio'));
    expect(bioPlaceholder.style?.fontSize, 14);
    expect(bioPlaceholder.style?.color, AppColors.textTertiary);
    expect(find.text('Home'), findsWidgets);
    expect(find.text('About'), findsNothing);
    expect(find.text('Activity'), findsNothing);
    expect(find.text('Comments'), findsNothing);
    expect(find.text('Leaderboard'), findsNothing);
    expect(find.text('Profiles'), findsNothing);
    final caption = find.text(
      'More features are on their way with Zoro… he just got lost again.',
    );
    expect(caption, findsOneWidget);
    expect(tester.widget<Text>(caption).textAlign, TextAlign.center);
    expect(find.text('More profile features'), findsNothing);
    expect(find.text('BLEACH'), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is CachedNetworkImage &&
            widget.imageUrl ==
                'https://custom-doodle.com/wp-content/uploads/doodle/auto-draft/one-piece-dancing-roronoa-zoro-doodle.gif' &&
            widget.fit == BoxFit.contain &&
            widget.width == 148 &&
            widget.height == 148,
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('zoro-coming-soon-gif')), findsOneWidget);
    expect(
      find.ancestor(
        of: caption,
        matching: find.byKey(const ValueKey('zoro-coming-soon-section')),
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('Edit profile'), findsOneWidget);
    expect(find.byTooltip('Settings'), findsOneWidget);
  });

  testWidgets('profile avatar and content sit slightly higher together', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_app(auth));

    expect(
      tester
          .getTopLeft(
            find.byWidgetPredicate(
              (widget) =>
                  widget is Semantics &&
                  widget.properties.label == 'Home avatar',
            ),
          )
          .dy,
      lessThan(125),
    );
    final profileName = tester.widget<Text>(find.text('Home').last);
    expect(profileName.style?.fontSize, 22);
    expect(tester.getTopLeft(find.text('Home').last).dy, lessThan(223));
  });

  testWidgets('settings is one direct icon, not a menu', (tester) async {
    await tester.pumpWidget(_app(auth));
    expect(find.byTooltip('Profile menu'), findsNothing);
    expect(find.byIcon(Icons.settings_outlined), findsOneWidget);
    expect(find.text('Pair a TV'), findsNothing);
  });

  testWidgets('fits a narrow phone without overflow', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(_app(auth));
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows the active viewer bio without a duplicate profiles row', (
    tester,
  ) async {
    final guest = await tester.runAsync(() => profiles.create('Guest'));
    await profiles.switchTo(guest!.id);
    await tester.runAsync(
      () => profiles.update(guest.id, bio: 'Reading tonight'),
    );
    await tester.pumpWidget(_app(auth));
    expect(find.text('Reading tonight'), findsOneWidget);
    final bio = tester.widget<Text>(find.text('Reading tonight'));
    expect(bio.style?.fontSize, 14);
    expect(bio.style?.color, AppColors.textSecondary);
    expect(find.text('Profiles'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('profile selector opens the existing profile chooser', (
    tester,
  ) async {
    await tester.pumpWidget(_app(auth));
    await tester.tap(find.byKey(const ValueKey('profile-home-switch')));
    await tester.pumpAndSettle();

    expect(find.text("Who's watching?"), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('signed-out profile asks the user to log in', (tester) async {
    await tester.pumpWidget(_app(auth));
    expect(find.text('Home'), findsWidgets);

    auth.signOut();
    await tester.pumpAndSettle();

    expect(find.text('Sign in'), findsOneWidget);
    expect(find.text('Home'), findsNothing);
    expect(find.byTooltip('Edit profile'), findsNothing);

    await tester.tap(find.text('Sign in'));
    await tester.pumpAndSettle();
    expect(find.text('Welcome back'), findsOneWidget);
  });

  group('desktop (Windows) layout', () {
    /// Runs [body] with Flutter reporting Windows, then restores the override
    /// (the test framework fails a test that leaves it set).
    Future<void> onWindows(Future<void> Function() body) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await body();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }

    testWidgets('fills the window and cannot scroll', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1294, 618));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await onWindows(() async {
        await tester.pumpWidget(_app(auth));

        expect(
          find.byKey(const ValueKey('profile-home-desktop')),
          findsOneWidget,
        );
        // No scrolling anywhere on the page, and so no scrollbar either.
        expect(find.byType(Scrollable), findsNothing);
        expect(find.byType(ListView), findsNothing);
        expect(find.byType(Scrollbar), findsNothing);
        // The page spans the whole window instead of a narrow centred column.
        final page = tester.getSize(
          find.byKey(const ValueKey('profile-home-desktop')),
        );
        expect(page.width, 1294);
        expect(page.height, 618);
        expect(tester.takeException(), isNull);
      });
    });

    testWidgets('Settings and Donate are their own buttons, not in a menu', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1294, 618));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await onWindows(() async {
        await tester.pumpWidget(_app(auth));

        expect(find.byTooltip('Settings'), findsOneWidget);
        expect(find.byTooltip('Donate'), findsOneWidget);
        expect(find.byIcon(Icons.settings_outlined), findsOneWidget);
        // The three-dots menu (and its Pair-a-TV entry) is a phone thing.
        expect(find.byTooltip('Profile menu'), findsNothing);
        expect(find.text('Pair a TV'), findsNothing);
        // Everything else on the page is still there.
        expect(find.byTooltip('Edit profile'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('profile-home-switch')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('zoro-coming-soon-gif')),
          findsOneWidget,
        );
        expect(find.text('My List'), findsOneWidget);
        expect(find.text('In progress'), findsOneWidget);
        expect(find.text('Completed'), findsOneWidget);
      });
    });

    // History and Settings left the Windows sidebar; the Profile page
    // buttons open the shell's in-frame pages through the openers.
    testWidgets('History and Settings buttons open the shell pages', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1294, 618));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final opened = <String>[];
      DesktopHistoryOpener.handler = () => opened.add('history');
      DesktopSettingsOpener.handler = () => opened.add('settings');
      addTearDown(() {
        DesktopHistoryOpener.handler = null;
        DesktopSettingsOpener.handler = null;
      });
      await onWindows(() async {
        await tester.pumpWidget(_app(auth));
        expect(find.byTooltip('History'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('profile-home-history')));
        await tester.tap(find.byKey(const ValueKey('profile-home-settings')));
        await tester.pump();
        expect(opened, ['history', 'settings']);
      });
    });

    for (final size in const [
      Size(1920, 1080),
      Size(1024, 600),
      Size(700, 420),
    ]) {
      testWidgets('fits a ${size.width.toInt()}x${size.height.toInt()} window '
          'without overflow or scrolling', (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await onWindows(() async {
          await tester.pumpWidget(_app(auth));
          expect(tester.takeException(), isNull);
          expect(find.byType(Scrollable), findsNothing);
          expect(find.text('Completed'), findsOneWidget);
        });
      });
    }

    testWidgets('is compact: stats share the name row and Zoro keeps his size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1294, 618));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await onWindows(() async {
        await tester.pumpWidget(_app(auth));
        final name = tester.getCenter(find.text('Home').last);
        final myList = tester.getCenter(find.text('My List'));
        // One band: the stats sit on the same row as the name, and close to it
        // (right after the name, not stranded at the far edge of the window).
        expect((myList.dy - name.dy).abs(), lessThan(40));
        expect(myList.dx, greaterThan(name.dx));
        expect(myList.dx - name.dx, lessThan(300));
        // The three stats are bunched together as one group.
        final inProgress = tester.getCenter(find.text('In progress'));
        final completed = tester.getCenter(find.text('Completed'));
        expect(inProgress.dx - myList.dx, lessThan(160));
        expect(completed.dx - inProgress.dx, lessThan(160));
        // The mascot is drawn at (close to) its natural size, not squashed.
        final zoro = tester.getRect(
          find.byKey(const ValueKey('zoro-coming-soon-gif')),
        );
        expect(zoro.width, greaterThanOrEqualTo(150));
        // And nothing is cut off at the bottom of the window.
        expect(zoro.bottom, lessThanOrEqualTo(618));
      });
    });

    testWidgets('a narrow window stacks the stats under the name', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(700, 520));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await onWindows(() async {
        await tester.pumpWidget(_app(auth));
        final name = tester.getCenter(find.text('Home').last);
        final myList = tester.getCenter(find.text('My List'));
        expect(myList.dy, greaterThan(name.dy));
        expect(tester.takeException(), isNull);
        expect(find.byType(Scrollable), findsNothing);
      });
    });

    testWidgets(
      'signed-out page keeps the Profile menu with Settings and Donate',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1294, 618));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await onWindows(() async {
          await tester.pumpWidget(_app(auth));
          auth.signOut();
          await tester.pumpAndSettle();

          expect(find.byTooltip('Profile menu'), findsOneWidget);
          await tester.tap(find.byTooltip('Profile menu'));
          await tester.pumpAndSettle();
          expect(find.text('App settings'), findsOneWidget);
          expect(find.text('Donate'), findsOneWidget);
          expect(find.text('Pair a TV'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        });
      },
    );

    testWidgets('switching profile stays on the Profile page', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1294, 618));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await onWindows(() async {
        await tester.pumpWidget(_app(auth));
        await tester.tap(find.byKey(const ValueKey('profile-home-switch')));
        await tester.pumpAndSettle();
        // A plain page route, not the fade picker route.
        expect(find.text("Who's watching?"), findsOneWidget);
        final route = ModalRoute.of(
          tester.element(find.text("Who's watching?")),
        );
        expect(route, isA<MaterialPageRoute<void>>());
        expect(route, isNot(isA<ProfilePickerRoute>()));
        await tester.pumpWidget(const SizedBox.shrink());
      });
    });

    testWidgets('the phone layout is unchanged off Windows', (tester) async {
      await tester.pumpWidget(_app(auth));
      expect(find.byKey(const ValueKey('profile-home-desktop')), findsNothing);
      // Upstream's phone page has one direct Settings icon and no menu.
      expect(find.byTooltip('Profile menu'), findsNothing);
      expect(find.byTooltip('Settings'), findsOneWidget);
      expect(find.byTooltip('Donate'), findsNothing);
      // The History button is Windows-only.
      expect(find.byKey(const ValueKey('profile-home-history')), findsNothing);
    });
  });
}

Widget _app(_TestAuthCubit auth) => BlocProvider<AuthCubit>.value(
  value: auth,
  child: const MaterialApp(home: ViewerProfileHomeScreen()),
);

class _TestViewerProfileStore extends ViewerProfileStore {
  @override
  Future<void> switchTo(String profileId) async {
    active.value = profiles.firstWhere((profile) => profile.id == profileId);
    revision.value++;
  }
}

class _TestAuthCubit extends Cubit<AuthState> implements AuthCubit {
  _TestAuthCubit()
    : super(
        const AuthState(
          status: AuthStatus.authenticated,
          user: AuthUser(
            id: 'user-1',
            name: 'Test user',
            email: 'test@example.com',
          ),
        ),
      );

  void signOut() => emit(const AuthState(status: AuthStatus.unauthenticated));

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
