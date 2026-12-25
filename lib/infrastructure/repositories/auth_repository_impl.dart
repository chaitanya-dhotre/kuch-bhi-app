import '../../services/sender_key_service.dart' show kP5AskAfterSignIn;
import '../../services/session_service.dart' show kSignedOutAt;
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:async';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:pocketbase/pocketbase.dart';
import 'package:path_provider/path_provider.dart';

import 'package:firebase_messaging/firebase_messaging.dart';

import '../../core/network/pocketbase_client.dart';
import '../../core/utils/jpeg_without_exif.dart';
import '../../data/local/database/app_database.dart';
import '../../data/local/database/contact_key_store.dart'
    show kOwnKeyMismatchSetting;
import '../../data/local/database/signal_store.dart' show SignalStore;
import '../../data/local/database/tables/app_settings_table.dart';
import '../../data/local/secure_storage/secure_storage_service.dart';
import '../../domain/entities/user.dart';
import '../../domain/repositories/auth_repository.dart';
import '../media/media_blob_store.dart' show wipeMediaCache;
import '../../services/app_config_service.dart' show kLegacyDeleteAfterSetting, kMaxMinVersionSetting, legacyDatePassedIn;
import '../../services/encryption_service.dart';
import '../../services/fcm_service.dart';
import '../../services/history_backup_service.dart';
import '../../features/chat/voice_draft_store.dart';

/// PB `users.update` body for a profile save: exactly these fields, never
/// `public_key` / `friend_code`. `avatar: null` clears the photo.
Map<String, dynamic> profileUpdateBody({
  required String displayName,
  required String username,
  String? about,
  bool clearAvatar = false,
}) =>
    {
      'display_name': displayName,
      'username': username.toLowerCase(),
      'about': about ?? '',
      if (clearAvatar) 'avatar': null,
    };

/// Email D-14: `password` or `google`, how this phone signed in. Wiped with
/// every table on sign-out.
const kSignInMethodSetting = 'sign_in_method';

/// True only for HTTP 400 `validation_not_unique` on field `username`.
bool isUsernameTaken(ClientException error) => isFieldTaken(error, 'username');

/// True only for HTTP 400 `validation_not_unique` on [field].
bool isFieldTaken(ClientException error, String field) {
  if (error.statusCode != 400) return false;
  final data = error.response['data'];
  if (data is! Map) return false;
  final fieldError = data[field];
  return fieldError is Map && fieldError['code'] == 'validation_not_unique';
}

/// Session-ended D-1/D-2: only a refused login (401 invalid, 403 sign-in
/// rule) ends it; offline, timeouts, 429, 5xx and rule 400/404 never do.
SessionCheck classifyRefreshError(Object error) =>
    error is ClientException &&
            (error.statusCode == 401 || error.statusCode == 403)
        ? SessionCheck.ended
        : SessionCheck.transient;

/// Session-ended D-5: the token's `iat`/`exp` for the log, decoded locally.
/// Never the token itself.
String tokenTimes(String token) {
  String at(Object? s) => s is num
      ? DateTime.fromMillisecondsSinceEpoch(s.toInt() * 1000, isUtc: true)
          .toIso8601String()
      : '?';
  try {
    final claims = json.decode(utf8.decode(
            base64Url.decode(base64Url.normalize(token.split('.')[1]))))
        as Map<String, dynamic>;
    return 'iat=${at(claims['iat'])} exp=${at(claims['exp'])}';
  } catch (_) {
    return 'iat=? exp=?';
  }
}

/// G3: the bound on ONE auth network call. Never wraps the session save
/// after it: a timed-out wait would leave key setup running under a retry.
const kAuthNetworkTimeout = Duration(seconds: 8);

Future<T> _bounded<T>(Future<T> call) async {
  try {
    return await call.timeout(kAuthNetworkTimeout);
  } on TimeoutException {
    throw const AuthException('Auth request timed out', code: 'timeout');
  } on SocketException {
    throw const AuthException('Server unreachable', code: '0');
  }
}

class AuthRepositoryImpl implements AuthRepository {
  AuthRepositoryImpl({
    required this.pbClient,
    required this.db,
    required this.storage,
    this.lastBackupUpload,
    this.oweRestore,
  });

  /// Signal P3: one last history-backup upload before sign-out, bounded by
  /// the callee (8 s). False: the wipe would lose message keys. Account
  /// deletion skips it.
  final Future<bool> Function()? lastBackupUpload;

  /// Round 2 D7: remembers, past the wipe, that the next sign-in here must
  /// restore the history backup.
  final Future<void> Function()? oweRestore;

  @visibleForTesting
  Future<String?> Function() getPushToken =
      () => FirebaseMessaging.instance.getToken();
  @visibleForTesting
  Future<void> Function() deletePushToken =
      () => FirebaseMessaging.instance.deleteToken();
  @visibleForTesting
  Stream<String> Function() pushTokenRefresh =
      () => FirebaseMessaging.instance.onTokenRefresh;

  final PocketBaseClient pbClient;
  final AppDatabase db;
  final SecureStorageService storage;

  StreamSubscription<String>? _fcmTokenSubscription;

  PocketBase get _pb => pbClient.pb;

  // ── Sign in ────────────────────────────────────────────────────

  @override
  Future<User> signInWithEmailPassword({
    required String email,
    required String password,
    bool newAccount = false,
  }) async {
    try {
      final authData = await _bounded(_pb
          .collection('users')
          .authWithPassword(email, password));
      // Email D-1: the server's authRule answers 403 for this; the same
      // check here holds the gate before that rule is live.
      if (!authData.record.getBoolValue('verified')) {
        pbClient.clearAuth();
        throw const AuthException('Email not confirmed', code: '403');
      }
      final user = _recordToUser(authData.record);
      await db.settingsDao.setSetting(kSignInMethodSetting, 'password');
      await _saveSession(user, newAccount: newAccount);
      return user;
    } on AuthException {
      rethrow;
    } on ClientException catch (e) {
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    } catch (e) {
      throw AuthException('Sign in failed: $e');
    }
  }

  /// The Google picker, then the hook's `signin` call. Null = cancelled.
  Future<({GoogleSignInAccount account, String idToken, http.Response response})?>
      _googleHookSignIn() async {
    final googleUser =
        await GoogleSignIn(scopes: ['email', 'profile']).signIn();
    if (googleUser == null) return null; // user cancelled
    final idToken = (await googleUser.authentication).idToken;
    if (idToken == null) {
      throw const AuthException('Failed to get Google ID token.');
    }
    final response = await _bounded(http.post(
      Uri.parse('${_pb.baseUrl}/api/hooks/google-auth'),
      headers: {'Content-Type': 'application/json'},
      body: json.encode({'idToken': idToken, 'action': 'signin'}),
    ));
    return (account: googleUser, idToken: idToken, response: response);
  }

  /// The hook's 200 body as token + record; anything else throws.
  ({String token, RecordModel record}) _hookSession(http.Response response) {
    if (response.statusCode != 200) {
      final body = json.decode(response.body);
      throw AuthException(body['message'] ?? 'Google auth failed',
          code: response.statusCode.toString());
    }
    final data = json.decode(response.body) as Map<String, dynamic>;
    final token = data['token'] as String?;
    final recordData = data['record'] as Map<String, dynamic>?;
    if (token == null || recordData == null) {
      throw const AuthException('Invalid Google auth response from server');
    }
    return (token: token, record: RecordModel.fromJson(recordData));
  }

  @override
  Future<GoogleAuthResult?> signInWithGoogle() async {
    try {
      final hook = await _googleHookSignIn();
      if (hook == null) return null; // user cancelled
      final (:account, :idToken, :response) = hook;
      final googleUser = account;
      if (response.statusCode == 404) {
        // No PocketBase record yet — caller (UI) must run onboarding.
        // Return the email / displayName / idToken so the onboarding
        // screen doesn't have to re-trigger the Google picker.
        return GoogleAuthResult(
          user: null,
          isNew: true,
          email: googleUser.email,
          displayName: googleUser.displayName,
          idToken: idToken,
        );
      }
      final (:token, :record) = _hookSession(response);
      _pb.authStore.save(token, record);
      final user = _recordToUser(record);
      await db.settingsDao.setSetting(kSignInMethodSetting, 'google');
      await _saveSession(user);
      return GoogleAuthResult(user: user, isNew: false);
    } on AuthException {
      rethrow;
    } on ClientException catch (e) {
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    } catch (e) {
      debugPrint('[Auth] Google sign-in FAILED: $e');
      throw AuthException('Google sign in failed: $e');
    }
  }

  @override
  Future<GoogleAuthResult> registerWithGoogle({
    required String idToken,
    required String displayName,
    required String username,
  }) async {
    try {
      // Create account via hook
      final response = await _bounded(http.post(
        Uri.parse('${_pb.baseUrl}/api/hooks/google-auth'),
        headers: {'Content-Type': 'application/json'},
        body: json.encode({
          'idToken': idToken,
          'action': 'register',
          'display_name': displayName,
          'username': username,
        }),
      ));
      if (response.statusCode != 200) {
        final body = json.decode(response.body);
        // F8: a field error once the hook answers one (decision 18).
        if (body is Map<String, dynamic> &&
            isUsernameTaken(ClientException(
                statusCode: response.statusCode, response: body))) {
          throw const UsernameTakenException();
        }
        throw AuthException(body['message'] ?? 'Google registration failed',
            code: response.statusCode.toString());
      }
      final data = json.decode(response.body) as Map<String, dynamic>;
      final token = data['token'] as String?;
      final recordData = data['record'] as Map<String, dynamic>?;
      if (token == null || recordData == null) {
        throw const AuthException('Invalid Google auth response from server');
      }
      final record = RecordModel.fromJson(recordData);
      _pb.authStore.save(token, record);
      final user = _recordToUser(record);
      await db.settingsDao.setSetting(kSignInMethodSetting, 'google');
      await _saveSession(user, newAccount: true);
      return GoogleAuthResult(user: user, isNew: true);
    } on AuthException {
      rethrow;
    } on UsernameTakenException {
      rethrow;
    } on ClientException catch (e) {
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    } catch (e) {
      debugPrint('[Auth] Google registration FAILED: $e');
      throw AuthException('Google registration failed: $e');
    }
  }

  // ── Register ───────────────────────────────────────────────────

  @override
  Future<void> register({
    required String email,
    required String password,
    required String displayName,
    required String username,
  }) async {
    try {
      final friendCode = await _generateUniqueFriendCode();
      await _bounded(_pb.collection('users').create(body: {
        'email':           email,
        'password':        password,
        'passwordConfirm': password,
        'display_name':    displayName,
        'username':        username,
        'friend_code':     friendCode,
      }));
    } on ClientException catch (e) {
      // D4: taken username / email land on their fields.
      if (isUsernameTaken(e)) throw const UsernameTakenException();
      if (isFieldTaken(e, 'email')) {
        throw const AuthException('Email taken', code: 'email_taken');
      }
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    } catch (e) {
      if (e is AuthException) rethrow;
      throw AuthException('Registration failed: $e');
    }
    // Email V2: create sends no mail. The account exists either way, and
    // Confirm your email can send it again, so a failure here only logs.
    try {
      await requestVerification(email);
    } catch (e) {
      debugPrint('[Auth] verification mail after sign-up failed: $e');
    }
  }

  @override
  Future<void> requestVerification(String email) async {
    try {
      await _bounded(_pb.collection('users').requestVerification(email));
    } on ClientException catch (e) {
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    }
  }

  @override
  Future<void> requestEmailChange(String newEmail) async {
    try {
      await _bounded(_pb.collection('users').requestEmailChange(newEmail));
    } on ClientException catch (e) {
      if (isFieldTaken(e, 'newEmail')) {
        throw const AuthException('Email taken', code: 'email_taken');
      }
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    }
  }

  // ── Password reset / Google picker ─────────────────────────────

  @override
  Future<void> requestPasswordReset(String email) async {
    try {
      await _bounded(_pb.collection('users').requestPasswordReset(email));
    } on ClientException catch (e) {
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    }
  }

  @override
  Future<void> forgetGoogleAccount() async {
    try {
      await GoogleSignIn().signOut();
    } catch (e) {
      debugPrint('[Auth] forgetGoogleAccount failed: $e');
    }
  }

  // ── Get current user ───────────────────────────────────────────

  /// Single source of truth for session restoration.
  ///
  /// Strategy:
  /// 1. If PocketBase has no token → not authenticated.
  /// 2. Call authRefresh() to validate token AND get fresh user data.
  /// 3. If refresh fails due to network → fall back to Drift cache.
  /// 4. If refresh fails due to invalid token → sign out, return null.
  @override
  Future<User?> getCurrentUser() async {
    debugPrint('[Auth] getCurrentUser. isAuthenticated: ${pbClient.isAuthenticated}');

    // F19: the JWT lives in secure storage only. A copy an older build left
    // in plain Drift is moved over once, then deleted.
    final driftToken =
        await db.settingsDao.getSetting(AppSettingsKeys.authToken);
    if (driftToken != null) {
      if (!pbClient.isAuthenticated && driftToken.isNotEmpty) {
        debugPrint('[Auth] Restoring token from Drift');
        _pb.authStore.save(driftToken, null);
        try {
          await storage.saveAuthToken(driftToken);
        } catch (e) {
          debugPrint('[Auth] SecureStorage save failed: $e');
        }
      }
      await db.settingsDao.deleteSetting(AppSettingsKeys.authToken);
    }
    if (!pbClient.isAuthenticated) {
      debugPrint('[Auth] Not authenticated');
      return null;
    }

    final userId = await db.settingsDao.getSetting(AppSettingsKeys.currentUserId);
    if (userId == null || userId.isEmpty) return null;

    // Return cached user immediately and refresh in the background.
    final cached = await db.usersDao.getUserById(userId);
    if (cached != null) {
      // Ensure current_user_id is written to Drift NOW so that _myId() in the
      // message repository resolves immediately without waiting for _backgroundRefresh.
      await db.settingsDao.setSetting(AppSettingsKeys.currentUserId, userId);

      // Detect reinstall: Drift token survived but SecureStorage (private key) was wiped.
      // In this case we must synchronously generate and upload the new key pair BEFORE
      // returning, so the messaging layer derives the correct conversation keys from the start.
      final existingPriv = await storage.getPrivateKey();
      if (existingPriv == null) {
        debugPrint('[Auth] Reinstall detected on restart — re-initialising encryption keys synchronously.');
        await _initEncryptionKeys(userId);
      }
      // NOTE: no refresh here — navigation re-runs this path, and every
      // refresh rotated the token (authStore.onChange → full SSE rebuild,
      // ~54x/25min). Refresh runs on cold start and resume only, via
      // refreshSessionThrottled() (app.dart).
      return _tableDataToUser(cached);
    }

    // No local cache at all — validate with the server once.
    try {
      debugPrint('[Auth] No cache, calling authRefresh...');
      final authData = await _pb.collection('users').authRefresh();
      debugPrint('[Auth] authRefresh succeeded: ${authData.record.id}');
      final user = _recordToUser(authData.record);
      await _saveSession(user);
      return user;
    } on ClientException catch (e) {
      debugPrint('[Auth] No cache and authRefresh failed (${e.statusCode}): $e');
    } catch (e) {
      debugPrint('[Auth] No cache and authRefresh failed: $e');
    }

    return null;
  }

  /// One login refresh. 401/403 = ended (D-1), anything else that fails
  /// leaves everything as it is (D-2). While ended it does not ask (D-4).
  Future<SessionCheck> _refresh() async {
    if (pbClient.sessionEnded.value) return SessionCheck.ended;
    // Signed out: no login to check (a tokenless refresh is always a 401).
    if (!pbClient.isAuthenticated) return SessionCheck.transient;
    final deadToken = _pb.authStore.token;
    try {
      final authData = await _pb.collection('users').authRefresh();
      final user = _recordToUser(authData.record);
      await _saveSession(user);
      debugPrint('[Auth] Background refresh done: ${user.id}');
      return SessionCheck.ok;
    } catch (e) {
      final result = classifyRefreshError(e);
      if (result == SessionCheck.ended) {
        final status = (e as ClientException).statusCode;
        debugPrint('[Auth] Session ended: status=$status '
            'detail=${e.response['message']} ${tokenTimes(deadToken)}');
      } else {
        debugPrint('[Auth] Background refresh failed: $e');
      }
      return result;
    }
  }

  DateTime? _lastAuthRefresh;
  static const _authRefreshInterval = Duration(minutes: 30);

  /// Session refresh, throttled to once per 30 minutes. Called on cold start
  /// and resume (app.dart), never from navigation (every navigation used to
  /// authRefresh, rotate the token, and rebuild all SSE subscriptions).
  @override
  Future<SessionCheck> refreshSessionThrottled() async {
    final now = DateTime.now();
    if (_lastAuthRefresh != null &&
        now.difference(_lastAuthRefresh!) < _authRefreshInterval) {
      return SessionCheck.ok;
    }
    _lastAuthRefresh = now;
    return _refresh();
  }

  DateTime? _lastSessionCheck;
  static const _sessionCheckInterval = Duration(seconds: 60);

  @override
  Future<SessionCheck> checkSession() async {
    final now = DateTime.now();
    if (_lastSessionCheck != null &&
        now.difference(_lastSessionCheck!) < _sessionCheckInterval) {
      return SessionCheck.transient;
    }
    _lastSessionCheck = now;
    return _refresh();
  }

  @override
  void markSessionEnded() => pbClient.sessionEnded.value = true;

  @override
  Future<User?> signInAgain({
    required String userId,
    required String identity,
    String? password,
  }) async {
    try {
      final String token;
      final RecordModel record;
      if (password != null) {
        // Not authWithPassword: it saves into the store before the D-8 check,
        // and the empty header keeps the dead token off the request.
        final data = await _bounded(_pb.send<Map<String, dynamic>>(
          '/api/collections/users/auth-with-password',
          method: 'POST',
          body: {'identity': identity, 'password': password},
          headers: const {'Authorization': ''},
        ));
        token = data['token'] as String;
        record = RecordModel.fromJson(data['record'] as Map<String, dynamic>);
      } else {
        final hook = await _googleHookSignIn();
        if (hook == null) return null;
        if (hook.response.statusCode == 404) {
          throw const AuthException('No account', code: kWrongAccount);
        }
        final session = _hookSession(hook.response);
        token = session.token;
        record = session.record;
      }
      if (record.id != userId) {
        throw const AuthException('Different account', code: kWrongAccount);
      }
      if (password != null && !record.getBoolValue('verified')) {
        throw const AuthException('Email not confirmed', code: '403');
      }
      // The token event resumes the outbox (D-9); then realtime and resync
      // restart on the cleared flag, already with the new token.
      _pb.authStore.save(token, record);
      pbClient.sessionEnded.value = false;
      final user = _recordToUser(record);
      await db.settingsDao.setSetting(
          kSignInMethodSetting, password != null ? 'password' : 'google');
      await _saveSession(user);
      return user;
    } on AuthException {
      rethrow;
    } on ClientException catch (e) {
      throw AuthException(_parseErrorMessage(e),
          code: e.statusCode.toString());
    } catch (e) {
      throw AuthException('Sign in again failed: $e');
    }
  }

  // ── Sign out ───────────────────────────────────────────────────

  @override
  Future<bool> signOut({bool force = false}) async {
    // Never wipe before this: the wipe deletes the only other copy of the
    // newest message keys. Nothing waiting = no request (round 2 D7).
    final upload = lastBackupUpload;
    if (!force &&
        upload != null &&
        !pbClient.sessionEnded.value &&
        !await upload()) {
      return false;
    }
    await _fcmTokenSubscription?.cancel();
    _fcmTokenSubscription = null;
    await _clearPushLater();
    try {
      await oweRestore?.call();
    } catch (e) {
      debugPrint('[Auth] restore mark failed: $e');
    }
    await _wipeLocal();
    return true;
  }

  /// The clean-up of the last sign-out's push token while it still runs.
  Future<void>? _pushCleanup;
  @visibleForTesting
  Duration pushCleanupWait = kAuthNetworkTimeout;

  /// F14: this phone must stop getting the old account's pushes. Best effort
  /// and not waited for (D7), so the old login goes along explicitly: the
  /// SDK would attach whatever login is stored when the request starts.
  Future<void> _clearPushLater() async {
    final userId =
        await db.settingsDao.getSetting(AppSettingsKeys.currentUserId);
    final token = _pb.authStore.token;
    Future<void> quiet(String what, Future<Object?> Function() call) async {
      try {
        await call();
      } catch (e) {
        debugPrint('[Auth] sign-out $what failed: $e');
      }
    }

    late final Future<void> work;
    Future<void> run() async {
      await Future.wait([
        if (userId != null &&
            userId.isNotEmpty &&
            pbClient.isAuthenticated &&
            !pbClient.sessionEnded.value)
          quiet('clear fcm_token', () => _pb.collection('users').update(userId,
              body: {'fcm_token': ''}, headers: {'Authorization': token})),
        quiet('deleteToken', () async => deletePushToken()),
      ]);
      if (identical(_pushCleanup, work)) _pushCleanup = null;
    }

    _pushCleanup = work = run();
  }

  /// B1: the next sign-in must start CLEAN — wipe every table (messages,
  /// conversations, members, receipts, starred/deleted sync state) and all
  /// session secrets (auth token, group/contact key caches). Sign-out keeps
  /// the keypair: with the DB wiped it opens nothing, and it keeps the same
  /// account's re-login history readable. Account deletion drops it too
  /// (D-8). Late in-flight writes from timers fail harmlessly against empty
  /// tables; the router has already redirected to splash.
  Future<void> _wipeLocal({bool dropKeyPair = false}) async {
    if (dropKeyPair) {
      // Before clearSession: the scoped slot is found via the session's id.
      try {
        await storage.deleteKeyPair();
      } catch (e) {
        debugPrint('[Auth] keypair wipe failed: $e');
      }
      try {
        await storage.deleteIdentitySlots(); // signal §3: account deletion only
      } catch (e) {
        debugPrint('[Auth] identity slot wipe failed: $e');
      }
    }
    pbClient.clearAuth();
    try {
      await storage.clearSession();
    } catch (e) {
      debugPrint('[Auth] secure storage wipe failed: $e');
    }
    // Signal P1 (§2): the highest gate seen survives sign-out, so a server
    // that later serves a lower value can't move any chat back.
    final maxGate = await db.settingsDao.getSetting(kMaxMinVersionSetting);
    // Signal P6: so is the legacy deletion date (the routing reads it
    // before the next sign-in's first refresh).
    final legacyDate =
        await db.settingsDao.getSetting(kLegacyDeleteAfterSetting);
    for (final table in db.allTables) {
      await db.delete(table).go();
    }
    if (maxGate != null) {
      await db.settingsDao.setSetting(kMaxMinVersionSetting, maxGate);
    }
    if (legacyDate != null) {
      await db.settingsDao.setSetting(kLegacyDeleteAfterSetting, legacyDate);
    }
    // Signal P5 (D5): the sender keys held here are gone; after the next
    // sign-in, ask each group for new ones.
    await db.settingsDao.setSetting(kP5AskAfterSignIn, '1');
    await db.settingsDao.setSetting(
        kSignedOutAt, '${DateTime.now().millisecondsSinceEpoch}');
    pbClient.sessionEnded.value = false; // after clearAuth: nothing resumes
    await db.contactKeys.clear(); // raw-SQL table, not in allTables
    // Signal P1 raw-SQL tables (not in allTables either). Content and media
    // keys are sealed with the device key clearSession just wiped.
    // Signal P2's sig_* tables are sealed with it too.
    for (final t in [
      'content_keys',
      'media_keys',
      'chat_floors',
      'backup_queue', // signal P3
      'chain_steps', // signal P5
      ...SignalStore.tables,
    ]) {
      await db.customStatement('DELETE FROM $t');
    }
    await wipeMediaCache();
    await wipeVoiceDrafts(getApplicationDocumentsDirectory);
    await FcmService.clearAll();
  }

  static Future<void> _bestEffort(
      String what, Future<Object?> Function() call) async {
    try {
      await call().timeout(kAuthNetworkTimeout);
    } catch (e) {
      debugPrint('[Auth] sign-out $what failed: $e');
    }
  }

  // ── Delete account ─────────────────────────────────────────────

  @override
  Future<String?> freshGoogleIdToken() async {
    try {
      final google = GoogleSignIn(scopes: ['email', 'profile']);
      await google.signOut(); // D-10: always the picker, never a cached pick
      final account = await google.signIn();
      if (account == null) return null;
      return (await account.authentication).idToken;
    } catch (e) {
      debugPrint('[Auth] Google re-auth failed: $e');
      throw const AuthException('Google re-auth failed', code: 'google');
    }
  }

  /// Spec A5: the server route (part 1) deletes the account in one
  /// transaction; only then is this phone wiped, keypair included (D-8).
  /// No FCM clear: the server already blanked the token.
  @override
  Future<void> deleteAccount({String? password, String? googleIdToken}) async {
    try {
      // Not the 8 s auth bound: a timeout after the server finished would
      // report "nothing was changed" for a deleted account.
      await _pb.send<dynamic>(
        '/api/kb/delete-account',
        method: 'POST',
        body: {
          if (password != null) 'password': password,
          if (googleIdToken != null) 'google_id_token': googleIdToken,
        },
      ).timeout(const Duration(seconds: 30));
    } on TimeoutException {
      throw const AuthException('Delete timed out', code: 'timeout');
    } on ClientException catch (e) {
      throw AuthException('Delete failed: ${e.response['message']}',
          code: e.statusCode.toString());
    }
    await _fcmTokenSubscription?.cancel();
    _fcmTokenSubscription = null;
    await _bestEffort(
        'deleteToken', () async => deletePushToken());
    await _wipeLocal(dropKeyPair: true);
    await forgetGoogleAccount();
  }

  // ── FCM / public key ───────────────────────────────────────────

  @override
  Future<void> updateFcmToken(String token) async {
    if (!pbClient.isAuthenticated) return;
    final userId = await db.settingsDao
        .getSetting(AppSettingsKeys.currentUserId);
    if (userId == null || userId.isEmpty) return;
    try {
      await _pb.collection('users')
          .update(userId, body: {'fcm_token': token});
    } catch (_) {}
  }

  @override
  Future<void> updatePublicKey(String publicKeyBase64) async {
    if (!pbClient.isAuthenticated) return;
    final userId = await db.settingsDao
        .getSetting(AppSettingsKeys.currentUserId);
    if (userId == null || userId.isEmpty) return;
    // Signal P6: nothing writes `users.public_key` after the legacy deletion
    // date (`keepOwnKey` comes through here too).
    if (await legacyDatePassedIn(db)) return;
    await _pb.collection('users')
        .update(userId, body: {'public_key': publicKeyBase64});
  }

  // ── Session save ───────────────────────────────────────────────

  Future<void> _saveSession(User user, {bool newAccount = false}) async {
    final token = _pb.authStore.token;

    // Save token + userId to SecureStorage (primary).
    // Writing userId here lets _myId() resolve immediately via SecureStorage
    // fallback before the Drift write below has a chance to complete.
    try {
      await storage.saveAuthToken(token);
      await storage.saveCurrentUserId(user.id);
    } catch (e) {
      debugPrint('[Auth] SecureStorage save failed: $e');
    }

    // F19: never a Drift copy of the token (plain SQLite); only the id.
    await db.settingsDao.setSetting(
        AppSettingsKeys.currentUserId, user.id);

    await _cacheUserLocally(user);
    debugPrint('[Auth] Session saved. userId: ${user.id}');

    _ensureFcmTokenListener();

    final cleanup = _pushCleanup;
    if (cleanup == null) {
      await _registerPush(user.id);
    } else {
      unawaited(_registerPushAfter(cleanup, user.id));
    }

    // Generate encryption key pair if this is a new device.
    await _initEncryptionKeys(user.id, newAccount: newAccount);
  }

  /// Registers this phone's push token with the server. [force]: also when
  /// it looks unchanged.
  Future<void> _registerPush(String userId, {bool force = false}) async {
    try {
      final fcmToken = await getPushToken();
      if (fcmToken != null && fcmToken.isNotEmpty) {
        final lastToken = await db.settingsDao.getSetting('last_fcm_token');
        if (force || fcmToken != lastToken) {
          await _pb.collection('users').update(userId, body: {
            'fcm_token': fcmToken,
          }).timeout(kAuthNetworkTimeout);
          await db.settingsDao.setSetting('last_fcm_token', fcmToken);
          debugPrint('[FCM] Token registered for user $userId');
        }
      }
    } catch (e) {
      debugPrint('[FCM] Token registration failed: $e');
    }
  }

  /// Signed in again while the last sign-out's clean-up still runs: its late
  /// clear or token delete would undo a registration made before it, and the
  /// account would silently get no notifications. So register after it, and
  /// on a clean-up that hangs, now and again after it.
  Future<void> _registerPushAfter(Future<void> cleanup, String userId) async {
    Future<void> register() async {
      final now =
          await db.settingsDao.getSetting(AppSettingsKeys.currentUserId);
      if (now == userId && pbClient.isAuthenticated) {
        await _registerPush(userId, force: true);
      }
    }

    try {
      await cleanup.timeout(pushCleanupWait);
    } on TimeoutException {
      await register();
      await cleanup;
    }
    await register();
  }

  @override
  Future<User> updateProfile({
    required String displayName,
    required String username,
    String? about,
    File? avatarFile,
    bool clearAvatar = false,
  }) async {
    // A cold start restores the token with a null record (getCurrentUser),
    // so fall back to the cached signed-in id.
    final id = _pb.authStore.record?.id ??
        await db.settingsDao.getSetting(AppSettingsKeys.currentUserId);
    if (id == null || id.isEmpty) throw StateError('No signed-in user');
    final body = profileUpdateBody(
      displayName: displayName,
      username: username,
      about: about,
      clearAvatar: clearAvatar,
    );
    try {
      final record = await _pb.collection('users').update(
        id,
        body: body,
        files: [
          if (avatarFile != null)
            http.MultipartFile.fromBytes(
              'avatar',
              await jpegWithoutExif(avatarFile),
              filename: 'avatar.jpg',
            ),
        ],
      );
      final user = _recordToUser(record);
      await _cacheUserLocally(user);
      return user;
    } on ClientException catch (e) {
      if (isUsernameTaken(e)) throw const UsernameTakenException();
      rethrow;
    }
  }

  // ── Helpers ────────────────────────────────────────────────────

  Future<void> _cacheUserLocally(User user) async {
    await db.usersDao.upsertUser(UsersTableCompanion.insert(
      id:          user.id,
      displayName: user.displayName,
      username:    user.username,
      email:       Value(user.email),
      avatarUrl:   Value(user.avatarUrl),
      about:       Value(user.about),
      friendCode:  user.friendCode,
      publicKey:   Value(user.publicKey),
      isOnline:    Value(user.isOnline),
      createdAt:   user.createdAt,
      updatedAt:   DateTime.now(),
    ));
  }

  @visibleForTesting
  Future<void> initEncryptionKeysForTest(String userId,
          {bool newAccount = false}) =>
      _initEncryptionKeys(userId, newAccount: newAccount);

  Future<void> _initEncryptionKeys(String userId,
      {bool newAccount = false}) async {
    try {
      // Signal P6: after the legacy deletion date there is no old key to
      // adopt, check, make or publish.
      if (await legacyDatePassedIn(db)) return;
      final enc = EncryptionService(storage, pbClient);

      // One-time migration: claim the pre-scoping GLOBAL keypair — but only
      // if its public half matches THIS account's published key (the global
      // slot may belong to a different account that used the device before
      // per-user slots existed; if it doesn't match, leave it alone for its
      // owner to claim on their next login).
      if (await storage.getPrivateKey() == null) {
        try {
          final legacyPriv = await storage.getLegacyPrivateKey();
          final legacyPub  = await storage.getLegacyLocalPublicKey();
          if (legacyPriv != null && legacyPub != null) {
            final rec = await _pb.collection('users').getOne(userId);
            final serverPub = rec.getStringValue('public_key');
            if (serverPub.isNotEmpty && legacyPub == serverPub) {
              await storage.savePrivateKey(legacyPriv);
              await storage.saveLocalPublicKey(legacyPub);
              debugPrint('[Keys] Adopted legacy keypair for $userId.');
            }
          }
        } catch (e) {
          debugPrint('[Keys] legacy adoption failed: $e');
        }
      }

      // Check if secure storage already had a key pair before this session.
      // If both keys exist in storage, the key pair was NOT freshly generated.
      final existingPriv = await storage.getPrivateKey();
      final existingPub  = await storage.getLocalPublicKey();
      var hadExistingKeys = existingPriv != null && existingPub != null;

      // Belt-over-braces: scoped slots make cross-account confusion
      // impossible, but a mismatch against the server's published key means
      // THIS account rotated keys elsewhere — our slot is stale, drop and
      // restore-or-generate below.
      if (hadExistingKeys) {
        try {
          final record = await _pb.collection('users').getOne(userId);
          final serverPub = record.getStringValue('public_key');
          // F3 E1: a server key that differs from this phone's is never
          // acted on silently (a server writer could force a reset). The key
          // stays; the route asks the user to keep it or restore.
          if (serverPub.isNotEmpty && existingPub != serverPub) {
            debugPrint('[Keys] Server key differs from this phone — asking.');
            await db.settingsDao.setSetting(kOwnKeyMismatchSetting, serverPub);
          } else {
            await db.settingsDao.deleteSetting(kOwnKeyMismatchSetting);
          }
        } catch (e) {
          debugPrint('[Keys] pubkey mismatch check failed: $e');
        }
      }

      if (!hadExistingKeys) {
        // Private key is missing locally. Only a CONFIRMED "no backup" may
        // generate (K3): an unanswered check (blip, server down) would upload
        // a new public key over the backed-up one. The router waits out the
        // unknown state, and PIN setup generates for a keyless new account.
        // A just-created account (register, Google sign-up) can't have a
        // backup, so for it unknown means "none" — a blip must not send it to
        // Restore. A backup the server does report still wins.
        final hasBackup = await enc.tryHasPocketBaseBackup(userId) ??
            (newAccount ? false : null);
        if (hasBackup != false) {
          debugPrint(hasBackup == true
              ? '[Keys] Reinstall with server backup detected — skipping key generation to allow restore.'
              : '[Keys] Backup state unknown — skipping key generation.');
          return;
        }

        // Fresh install / new registration / reinstall without backup — generate a new key pair
        final pubKeyB64 = await enc.getPublicKeyBase64();
        debugPrint('[Keys] New device/reinstall detected — uploading fresh public key.');
        await updatePublicKey(pubKeyB64);
      } else {
        // Keys already existed in secure storage. Only upload if server is missing it.
        final record = await _pb.collection('users').getOne(userId);
        if (record.getStringValue('public_key').isEmpty) {
          final pubKeyB64 = await enc.getPublicKeyBase64();
          await updatePublicKey(pubKeyB64);
        }
      }
    } catch (e) {
      debugPrint('[Keys] initEncryptionKeys: $e');
    }
  }

  void _ensureFcmTokenListener() {
    if (_fcmTokenSubscription != null) return;
    _fcmTokenSubscription = pushTokenRefresh().listen(
      (token) {
        updateFcmToken(token);
      },
      onError: (e) => debugPrint('[FCM] Token refresh listener error: $e'),
    );
  }

  User _recordToUser(RecordModel record) {
    final avatar = record.getStringValue('avatar');
    return User(
      id:          record.id,
      displayName: record.getStringValue('display_name'),
      username:    record.getStringValue('username'),
      email:       record.getStringValue('email'),
      friendCode:  record.getStringValue('friend_code'),
      avatarUrl:   avatar.isEmpty ? null
          : '${_pb.baseUrl}/api/files/users/${record.id}/$avatar',
      about:       record.getStringValue('about').isEmpty ? null
          : record.getStringValue('about'),
      publicKey:   record.getStringValue('public_key').isEmpty ? null
          : record.getStringValue('public_key'),
      isOnline:    record.getBoolValue('is_online'),
      createdAt:   DateTime.tryParse(record.created) ?? DateTime.now(),
    );
  }

  User _tableDataToUser(UsersTableData data) => User(
    id:          data.id,
    displayName: data.displayName,
    username:    data.username,
    email:       data.email ?? '',
    friendCode:  data.friendCode,
    avatarUrl:   data.avatarUrl,
    about:       data.about,
    publicKey:   data.publicKey,
    isOnline:    data.isOnline,
    lastSeen:    data.lastSeen,
    createdAt:   data.createdAt,
  );

  String _parseErrorMessage(ClientException e) {
    try {
      final data = e.response['data'] as Map<String, dynamic>?;
      if (data != null) {
        for (final field in data.values) {
          final msg = (field as Map<String, dynamic>)['message'];
          if (msg != null) return msg.toString();
        }
      }
      return (e.response['message'] as String?)
          ?? 'An error occurred. Please try again.';
    } catch (_) {
      return 'An error occurred. Please try again.';
    }
  }

  String _generateFriendCode() {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    final rng   = Random.secure();
    return List.generate(6, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  Future<String> _generateUniqueFriendCode() async {
    while (true) {
      final code = _generateFriendCode();
      try {
        await _bounded(_pb.collection('users')
            .getFirstListItem('friend_code="$code"'));
      } on ClientException catch (e) {
        if (e.statusCode == 404) return code;
        rethrow;
      }
    }
  }
}

// Clean provider — no loading state, no _LoadingAuthRepository.
// pocketbaseClientProvider is a plain Provider overridden in main().
final authRepositoryProvider = Provider<AuthRepository>((ref) {
  return AuthRepositoryImpl(
    pbClient: ref.watch(pocketbaseClientProvider),
    db:       ref.read(appDatabaseProvider),
    storage:  ref.read(secureStorageProvider),
    lastBackupUpload: () =>
        ref.read(historyBackupServiceProvider).lastUpload(),
    oweRestore: () => ref.read(historyBackupServiceProvider).oweRestore(),
  );
});
