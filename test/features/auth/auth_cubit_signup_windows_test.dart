import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:watch_app/core/logging/app_logger.dart';
import 'package:watch_app/core/supabase/supabase_service.dart';
import 'package:watch_app/features/auth/auth_cubit.dart';

/// Windows sign-up outcomes (confirm email, email already registered) and
/// the failure logging, plus checks that the phone [AuthCubit.signUp] and
/// login messages are unchanged.
void main() {
  const email = 'tester@example.test';

  late _Auth fakeAuth;
  late AuthCubit cubit;

  setUp(() {
    AppLogger.instance.clearForTest();
    fakeAuth = _Auth();
    cubit = AuthCubit(_Sb(_Client(fakeAuth)));
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    await cubit.close();
    AppLogger.instance.clearForTest();
  });

  group('on Windows', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);

    test('no session after sign-up asks to confirm the email', () async {
      fakeAuth.signUpResponse = AuthResponse(user: _user([_identity()]));

      final outcome = await cubit.signUpDetailed('Joel', email, 'password1');

      expect(outcome, SignUpOutcome.confirmEmail);
      expect(cubit.state.error, isNull);
      expect(cubit.state.busy, isFalse);
      expect(cubit.state.isLoggedIn, isFalse);
    });

    test('a user with no identities means the email is taken', () async {
      fakeAuth.signUpResponse = AuthResponse(user: _user(const []));

      final outcome = await cubit.signUpDetailed('Joel', email, 'password1');

      expect(outcome, SignUpOutcome.alreadyRegistered);
      expect(cubit.state.error, kSignUpAlreadyRegistered);
    });

    test('"user already exists" from Supabase is the same message', () async {
      fakeAuth.signUpError = const AuthException(
        'User already registered',
        statusCode: '422',
        code: 'user_already_exists',
      );

      final outcome = await cubit.signUpDetailed('Joel', email, 'password1');

      expect(outcome, SignUpOutcome.alreadyRegistered);
      expect(cubit.state.error, kSignUpAlreadyRegistered);
    });

    test('other sign-up errors keep their message visible', () async {
      fakeAuth.signUpError = const AuthException(
        'Password is too weak',
        code: 'weak_password',
      );

      final outcome = await cubit.signUpDetailed('Joel', email, 'password1');

      expect(outcome, SignUpOutcome.failed);
      expect(cubit.state.error, 'Password is too weak');
    });

    test('failures are logged without the email address', () async {
      fakeAuth.signUpError = AuthException(
        'User $email already registered',
        code: 'user_already_exists',
      );
      fakeAuth.signInError = AuthException(
        'Bad login for $email',
        statusCode: '400',
        code: 'invalid_credentials',
      );

      await cubit.signUpDetailed('Joel', email, 'password1');
      await cubit.login(email, 'wrong-password');

      final log = AppLogger.instance.contents;
      expect(log, contains('auth: sign-up failed'));
      expect(log, contains('auth: sign-in failed (code=invalid_credentials'));
      expect(log, isNot(contains('tester')));
      expect(log, isNot(contains('wrong-password')));
    });

    test('login with an unconfirmed email says so', () async {
      fakeAuth.signInError = const AuthException(
        'Email not confirmed',
        code: 'email_not_confirmed',
      );

      expect(await cubit.login(email, 'password1'), isFalse);
      expect(cubit.state.error, kLoginEmailNotConfirmed);
    });

    test('clearError drops a shown message', () async {
      fakeAuth.signUpResponse = AuthResponse(user: _user(const []));
      await cubit.signUpDetailed('Joel', email, 'password1');

      cubit.clearError();

      expect(cubit.state.error, isNull);
    });
  });

  group('on phone (unchanged)', () {
    test('signUp without a session still reports "Sign up failed"', () async {
      fakeAuth.signUpResponse = AuthResponse(user: _user(const []));

      expect(await cubit.signUp('Joel', email, 'password1'), isFalse);
      expect(cubit.state.error, 'Sign up failed');
      expect(AppLogger.instance.contents, isEmpty);
    });

    test('signUp shows the raw Supabase message', () async {
      fakeAuth.signUpError = const AuthException(
        'User already registered',
        code: 'user_already_exists',
      );

      expect(await cubit.signUp('Joel', email, 'password1'), isFalse);
      expect(cubit.state.error, 'User already registered');
    });

    test('unconfirmed login keeps "Invalid email or password"', () async {
      fakeAuth.signInError = const AuthException(
        'Email not confirmed',
        code: 'email_not_confirmed',
      );

      expect(await cubit.login(email, 'password1'), isFalse);
      expect(cubit.state.error, 'Invalid email or password');
      expect(AppLogger.instance.contents, isEmpty);
    });
  });
}

/// A Supabase user returned by sign-up with the given [identities].
User _user(List<UserIdentity> identities) => User(
  id: 'user-1',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-01-01T00:00:00Z',
  identities: identities,
);

/// One email identity, as Supabase returns for a brand-new account.
UserIdentity _identity() => const UserIdentity(
  id: 'identity-1',
  userId: 'user-1',
  identityData: {},
  identityId: 'identity-1',
  provider: 'email',
  createdAt: null,
  lastSignInAt: null,
);

/// [SupabaseService] handing out the fake client.
class _Sb implements SupabaseService {
  _Sb(this._client);

  final SupabaseClient _client;

  @override
  SupabaseClient get client => _client;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// [SupabaseClient] exposing only the fake auth client.
class _Client implements SupabaseClient {
  _Client(this._auth);

  final GoTrueClient _auth;

  @override
  GoTrueClient get auth => _auth;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Auth client whose sign-up/sign-in answers are set per test. No session
/// is ever stored, so [currentUser] stays null like after a sign-up that
/// needs email confirmation.
class _Auth implements GoTrueClient {
  AuthResponse signUpResponse = AuthResponse();
  AuthException? signUpError;
  AuthException? signInError;

  @override
  User? get currentUser => null;

  @override
  Session? get currentSession => null;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #signUp) {
      final error = signUpError;
      return error == null
          ? Future<AuthResponse>.value(signUpResponse)
          : Future<AuthResponse>.error(error);
    }
    if (invocation.memberName == #signInWithPassword) {
      return Future<AuthResponse>.error(
        signInError ?? const AuthException('Invalid login credentials'),
      );
    }
    return super.noSuchMethod(invocation);
  }
}
