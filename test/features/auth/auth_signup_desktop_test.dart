import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:watch_app/core/app_mode.dart';
import 'package:watch_app/features/auth/auth_cubit.dart';
import 'package:watch_app/features/auth/auth_screens.dart';

/// Windows sign-up form results: "check your email" moves to the login view,
/// an email that already has an account shows a clear boxed message, and
/// the phone form still calls the plain [AuthCubit.signUp].
void main() {
  late _FakeAuth auth;

  setUp(() async {
    await GetIt.instance.reset();
    auth = _FakeAuth();
    GetIt.instance.registerSingleton<AppMode>(const AppMode(isTv: false));
  });

  tearDown(() async {
    await auth.close();
    await GetIt.instance.reset();
  });

  Future<void> pumpSignup(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      BlocProvider<AuthCubit>.value(
        value: auth,
        child: const MaterialApp(home: SignupScreen()),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> fillAndSubmit(WidgetTester tester) async {
    await tester.enterText(
      find.byKey(const ValueKey('auth-signup-name')),
      'Joel',
    );
    await tester.enterText(
      find.byKey(const ValueKey('auth-signup-email')),
      'joel@example.test',
    );
    await tester.enterText(
      find.byKey(const ValueKey('auth-signup-password')),
      'password1',
    );
    await tester.tap(find.text('Create account').last);
    await tester.pumpAndSettle();
  }

  windowsTest('confirm-email sign-up opens login with a notice', (
    tester,
  ) async {
    auth.outcome = SignUpOutcome.confirmEmail;
    await pumpSignup(tester);
    await fillAndSubmit(tester);

    expect(auth.detailedCalls, 1);
    expect(auth.plainCalls, 0);
    expect(find.byType(SignupScreen), findsNothing);
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('auth-login-notice')), findsOneWidget);
    expect(find.text(kSignUpConfirmEmail), findsOneWidget);
    final email = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const ValueKey('auth-login-email')),
        matching: find.byType(TextField),
      ),
    );
    expect(email.controller!.text, 'joel@example.test');
  });

  windowsTest('taken email shows a boxed message on the form', (tester) async {
    auth.outcome = SignUpOutcome.alreadyRegistered;
    await pumpSignup(tester);
    await fillAndSubmit(tester);

    expect(find.byType(SignupScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('auth-error-message')), findsOneWidget);
    expect(find.text(kSignUpAlreadyRegistered), findsOneWidget);
  });

  windowsTest('switching to login clears the sign-up error', (tester) async {
    auth.outcome = SignUpOutcome.alreadyRegistered;
    await pumpSignup(tester);
    await fillAndSubmit(tester);

    await tester.tap(find.text('Already have an account? Log in'));
    await tester.pumpAndSettle();

    expect(find.byType(LoginScreen), findsOneWidget);
    expect(find.text(kSignUpAlreadyRegistered), findsNothing);
  });

  testWidgets('phone sign-up still uses the plain signUp', (tester) async {
    await pumpSignup(tester);
    await fillAndSubmit(tester);

    expect(auth.plainCalls, 1);
    expect(auth.detailedCalls, 0);
    expect(find.byKey(const ValueKey('auth-error-message')), findsNothing);
    expect(find.text('Sign up failed'), findsOneWidget);
  });
}

/// Signed-out auth cubit whose sign-up result is chosen per test.
class _FakeAuth extends Cubit<AuthState> implements AuthCubit {
  _FakeAuth() : super(const AuthState(status: AuthStatus.unauthenticated));

  SignUpOutcome outcome = SignUpOutcome.failed;
  int detailedCalls = 0;
  int plainCalls = 0;

  @override
  Future<SignUpOutcome> signUpDetailed(
    String name,
    String email,
    String password,
  ) async {
    detailedCalls++;
    emit(
      state.copyWith(
        error: () => outcome == SignUpOutcome.alreadyRegistered
            ? kSignUpAlreadyRegistered
            : null,
      ),
    );
    return outcome;
  }

  @override
  Future<bool> signUp(String name, String email, String password) async {
    plainCalls++;
    emit(state.copyWith(error: () => 'Sign up failed'));
    return false;
  }

  @override
  void clearError() => emit(state.copyWith(error: () => null));

  @override
  noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A widget test run with Windows as the target platform (the variant
/// restores the platform afterwards, as flutter_test requires).
void windowsTest(String description, WidgetTesterCallback body) => testWidgets(
  description,
  body,
  variant: TargetPlatformVariant.only(TargetPlatform.windows),
);
