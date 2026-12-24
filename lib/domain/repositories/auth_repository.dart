import 'dart:io';

import '../entities/user.dart';

/// Abstract contract for authentication operations.
/// The UI and providers depend ONLY on this interface —
/// never on the concrete PocketBase implementation.
abstract class AuthRepository {

  /// Sign in with email and password.
  /// Throws [AuthException] on failure; code `'403'` = email not confirmed
  /// yet. [newAccount]: the first sign-in after Confirm your email (K3).
  Future<User> signInWithEmailPassword({
    required String email,
    required String password,
    bool newAccount = false,
  });

  /// Email spec A1: mail a verification link. Throws [AuthException].
  Future<void> requestVerification(String email);

  /// Email spec A4: mail a confirm link to [newEmail]. Throws
  /// [AuthException]; code `'email_taken'` when another account has it.
  Future<void> requestEmailChange(String newEmail);

  /// Full Google OAuth: authenticates against PocketBase (creating the
  /// account when it doesn't exist yet). Returns null when cancelled.
  /// [GoogleAuthResult.isNew] tells the UI whether to run onboarding.
  /// Throws [AuthException] on failure.
  Future<GoogleAuthResult?> signInWithGoogle();

  /// Step-2 of Google sign-in: takes the Google idToken + user-confirmed
  /// display name and username, and creates the PocketBase account via
  /// the hook. On success returns the authenticated [User].
  Future<GoogleAuthResult> registerWithGoogle({
    required String idToken,
    required String displayName,
    required String username,
  });

  /// Register a new account and ask for its verification mail. Does not
  /// sign in: the account can't until its email is confirmed (email A1).
  /// Auto-generates a unique friend code.
  /// Throws [AuthException] on failure.
  Future<void> register({
    required String email,
    required String password,
    required String displayName,
    required String username,
  });

  /// Returns the currently authenticated user from local cache.
  /// Returns null if not authenticated.
  Future<User?> getCurrentUser();

  /// Backs up what is waiting (8 s at most), then clears this phone. False,
  /// with nothing cleared: the newest messages' keys could not be saved, and
  /// only [force] signs out without them.
  Future<bool> signOut({bool force = false});

  /// Throttled (30 min) login refresh, on cold start and resume. A skipped
  /// call answers [SessionCheck.ok].
  Future<SessionCheck> refreshSessionThrottled();

  /// Session-ended D-1: one unthrottled login refresh after a 401, at most
  /// once per 60 s (a skipped call answers [SessionCheck.transient]).
  Future<SessionCheck> checkSession();

  /// Session-ended D-3/D-4: pauses realtime and resync. Wipes nothing.
  void markSessionEnded();

  /// Session-ended D-8/D-9: signs [userId] back in with [password], or with
  /// Google when it is null (null result = picker cancelled). A different
  /// account throws [AuthException] code [kWrongAccount] and saves nothing.
  Future<User?> signInAgain({
    required String userId,
    required String identity,
    String? password,
  });

  /// Permanently delete the account through the server route, then wipe
  /// this phone (keypair included). Needs [password] or [googleIdToken].
  /// Throws [AuthException] (code = HTTP status, `'0'`, or `'timeout'`);
  /// on a throw nothing was changed here.
  Future<void> deleteAccount({String? password, String? googleIdToken});

  /// D-10: a fresh Google ID token from the account picker, for deletion.
  /// Null when cancelled.
  Future<String?> freshGoogleIdToken();

  /// Update FCM token on the server.
  /// Called on app launch and when FCM token refreshes.
  Future<void> updateFcmToken(String token);

  /// Update the user's public encryption key on the server.
  /// Called once after key generation on first login.
  Future<void> updatePublicKey(String publicKeyBase64);

  /// Update display name, username, about and avatar for the signed-in user.
  /// Throws [UsernameTakenException] when the username is already in use.
  Future<User> updateProfile({
    required String displayName,
    required String username,
    String? about,
    File? avatarFile,
    bool clearAvatar = false,
  });

  /// Ask PocketBase to email a password-reset link (bounded at 8s).
  /// PocketBase answers the same whether or not the email has an account.
  /// Throws [AuthException] on failure.
  Future<void> requestPasswordReset(String email);

  /// Best effort: sign the Google picker out so the account chooser shows
  /// on the next Google sign-in. Never throws.
  Future<void> forgetGoogleAccount();
}

/// Session-ended D-1/D-2: what a login refresh told us.
enum SessionCheck { ok, ended, transient }

/// [AuthException.code] for a sign-in again by another account (D-8).
const kWrongAccount = 'wrong_account';

/// Result of a full Google OAuth sign-in.
///
/// For an existing account, [user] is non-null and [isNew] is `false`.
/// For a brand-new account (the hook returned 404 — no PB record yet),
/// [user] is null, [isNew] is `true`, and the prefill fields
/// ([email], [displayName], [idToken]) are populated so the UI can
/// route to [GoogleOnboardingScreen] without re-triggering the
/// Google account picker.
class GoogleAuthResult {
  const GoogleAuthResult({
    required this.user,
    required this.isNew,
    this.email,
    this.displayName,
    this.idToken,
    this.photoFailed = false,
  });
  final User? user;

  /// True when PocketBase needs to create this account.
  final bool isNew;

  /// Prefill for the onboarding screen — only populated when [isNew].
  final String? email;
  final String? displayName;
  final String? idToken;

  /// Onboarding only: the account exists but the picked photo didn't upload.
  final bool photoFailed;

  bool get needsOnboarding => isNew && user == null;
}

/// Typed exception for auth failures.
class AuthException implements Exception {
  const AuthException(this.message, {this.code});
  final String message;
  final String? code;

  @override
  String toString() => 'AuthException($code): $message';
}

/// The server rejected a profile save because the username is taken.
class UsernameTakenException implements Exception {
  const UsernameTakenException();

  @override
  String toString() => 'UsernameTakenException';
}
