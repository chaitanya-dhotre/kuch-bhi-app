import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../domain/entities/conversation.dart';
import '../../domain/repositories/auth_repository.dart';
import '../../features/auth/providers/auth_provider.dart';
import '../../features/auth/providers/encryption_sync_provider.dart';
import '../../features/auth/screens/backup_pin_screen.dart';
import '../../features/auth/screens/delete_account_screen.dart';
import '../../features/auth/screens/forgot_password_screen.dart';
import '../../features/auth/screens/google_onboarding_screen.dart';
import '../../features/auth/screens/confirm_email_screen.dart';
import '../../features/auth/screens/login_screen.dart';
import '../../features/auth/screens/own_key_changed_screen.dart';
import '../../features/auth/screens/register_screen.dart';
import '../../features/auth/screens/session_ended_screen.dart';
import '../../features/auth/screens/splash_screen.dart';
import '../../features/auth/screens/update_required_screen.dart';
import '../../features/app_lock/app_lock_settings_screen.dart';
import '../../features/chat/screens/chat_screen.dart';
import '../../features/friend_requests/screens/friend_requests_screen.dart';
import '../../features/home/screens/home_screen.dart';
import '../../features/media/screens/media_docs_screen.dart';
import '../../features/groups/screens/create_group_screen.dart';
import '../../features/groups/screens/group_settings_screen.dart';
import '../../features/profile/screens/edit_profile_screen.dart';
import '../../features/profile/screens/profile_screen.dart';
import '../../features/profile/screens/view_profile_screen.dart';
import '../../features/settings/screens/about_screen.dart';
import '../../features/settings/screens/change_email_screen.dart';
import '../../features/settings/screens/settings_screen.dart';
import '../../features/starred_messages/screens/starred_messages_screen.dart';
import '../theme/page_motion.dart';
import '../../services/app_config_service.dart';
import '../../services/encryption_service.dart';

class AppRoutes {
  AppRoutes._();
  static const String splash         = '/';
  static const String login          = '/login';
  static const String register       = '/register';
  static const String home           = '/home';
  static const String chat           = '/chat';
  static const String profile        = '/profile';
  static const String settings       = '/settings';
  static const String appLock        = '/settings/app-lock';
  static const String accountDeletion = '/settings/delete-account';
  static const String friendRequests = '/friend-requests';
  static const String addFriend      = '/add-friend';
  static const String about          = '/about';
  static const String starredMessages = '/starred/:conversationId';
  static const String mediaDocs       = '/media-docs/:conversationId';
  static const String createGroup     = '/create-group';
  static const String groupSettings   = '/group-settings';
  static const String backupPinSetup    = '/backup-pin/setup';
  static const String backupPinRestore  = '/backup-pin/restore';
  static const String backupPinChange   = '/backup-pin/change';
  static const String historyPrompt     = '/backup-pin/history'; // signal P3
  static const String historyUnlock = '/backup-pin/unlock'; // round 2 D7
  static const String identityPrompt = '/backup-pin/required'; // signal P4
  static const String identityRestore = '/backup-pin/restore-identity'; // P4 §3
  static const String forgotPassword    = '/forgot-password';
  static const String confirmEmail      = '/confirm-email';
  static const String changeEmail       = '/settings/change-email';
  static const String editProfile       = '/edit-profile';
  static const String viewProfile       = '/view-profile';
  static const String googleOnboarding  = '/google-onboarding';
  static const String ownKeyChanged     = '/own-key-changed';
  static const String sessionEnded      = '/session-ended';
  static const String updateRequired    = '/update-required';
}

/// Root navigator key — public so non-widget code (FcmService notification
/// tap routing) can navigate via `rootNavigatorKey.currentContext`.
final rootNavigatorKey = GlobalKey<NavigatorState>();

/// A refresh rebuilds a pushed stack from go_router's encoded copy, and without
/// a codec every `extra` comes back null. This one encodes a token and decodes
/// the same object, so a page keeps its data and its state. The stack holds the
/// object strongly while the page is open; the weak link lets it go afterwards.
/// shortcut: class instances only (Expando throws on a String or num extra),
/// wrap one in a class if a route ever needs that.
class _LiveExtraCodec extends Codec<Object?, Object?> {
  final _tokens = Expando<int>();
  final _live = <int, WeakReference<Object>>{};
  int _nextToken = 0;

  Object? _encode(Object? extra) {
    if (extra == null) return null;
    final known = _tokens[extra];
    if (known != null) return known;
    _live.removeWhere((_, object) => object.target == null);
    _live[_nextToken] = WeakReference(extra);
    return _tokens[extra] = _nextToken++;
  }

  @override
  late final encoder = _Converted(_encode);

  @override
  late final decoder = _Converted((token) => _live[token]?.target);
}

class _Converted extends Converter<Object?, Object?> {
  const _Converted(this._convert);
  final Object? Function(Object?) _convert;

  @override
  Object? convert(Object? input) => _convert(input);
}

/// A page that lost its `extra` can't draw, so it leaves instead of going grey.
/// Not a route redirect: go_router ignores one to the stack's base location,
/// which for a page pushed over Home is Home itself.
Widget _backToHome(BuildContext context) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (context.mounted) context.go(AppRoutes.home);
  });
  return const Scaffold();
}

class RouterRefreshNotifier extends ChangeNotifier {
  RouterRefreshNotifier(Ref ref) {
    ref.listen(authProvider, (previous, next) {
      debugPrint('[RouterRefresh] authProvider changed: $previous -> $next');
      notifyListeners();
    });
    ref.listen(encryptionSyncProvider, (previous, next) {
      debugPrint('[RouterRefresh] encryptionSyncProvider changed: $previous -> $next');
      notifyListeners();
    });
    // Signal P1: a raised version gate moves the app to the update screen.
    // Router tests without a PocketBase client have no gate to watch.
    try {
      ref.listen(appConfigProvider.select((c) => c.isBelowMinimum), (_, __) {
        notifyListeners();
      });
    } catch (_) {}
  }
}

/// Where the key-sync route sends a signed-in user. Remembers the user it
/// last answered keyOk for, so a reload for that same user (an auth
/// re-publish such as a profile save) leaves them where they are instead of
/// bouncing through the splash. Any other reload still waits on the splash.
class SyncRouteGate {
  String? _keyOkFor;

  String? redirect(
      String loc, AuthState? auth, AsyncValue<EncryptionSyncStatus> sync) {
    // Same user, keys untouched: keep keyOk so signing in again goes straight
    // back instead of through the splash.
    if (auth is AuthSessionEnded) return null;
    if (auth is! AuthAuthenticated) {
      _keyOkFor = null;
      return null;
    }
    if (sync.isLoading) {
      if (_keyOkFor == auth.user.id) return null;
      return loc == AppRoutes.splash ? null : AppRoutes.splash;
    }

    final syncStatus = sync.valueOrNull;
    _keyOkFor = syncStatus == EncryptionSyncStatus.keyOk ? auth.user.id : null;
    if (syncStatus == EncryptionSyncStatus.needsRestore) {
      if (loc != AppRoutes.backupPinRestore) return AppRoutes.backupPinRestore;
    } else if (syncStatus == EncryptionSyncStatus.needsSetup) {
      if (loc != AppRoutes.backupPinSetup) return AppRoutes.backupPinSetup;
    } else if (syncStatus == EncryptionSyncStatus.ownKeyChanged) {
      if (loc != AppRoutes.ownKeyChanged) return AppRoutes.ownKeyChanged;
    } else if (syncStatus == EncryptionSyncStatus.keyOk) {
      if (loc == AppRoutes.splash ||
          loc == AppRoutes.login ||
          loc == AppRoutes.sessionEnded ||
          loc == AppRoutes.register ||
          loc == AppRoutes.confirmEmail ||
          loc == AppRoutes.backupPinSetup ||
          loc == AppRoutes.backupPinRestore ||
          loc == AppRoutes.ownKeyChanged) {
        return AppRoutes.home;
      }
    }
    return null;
  }
}

/// Session-ended: while the login is refused, every screen but Sign in again
/// and Forgot password sends there (splash too). Back in, Sign in again
/// itself is left by [SyncRouteGate]; signed out, it goes to login.
String? sessionEndedRedirect(String loc, AuthState? auth) {
  if (auth is AuthSessionEnded) {
    return loc == AppRoutes.sessionEnded || loc == AppRoutes.forgotPassword
        ? null
        : AppRoutes.sessionEnded;
  }
  if (loc == AppRoutes.sessionEnded && auth is AuthUnauthenticated) {
    return AppRoutes.login;
  }
  return null;
}

bool _belowMinimum(Ref ref) {
  try {
    return ref.read(appConfigProvider).isBelowMinimum;
  } catch (_) {
    return false; // no PocketBase client (router tests): no gate
  }
}

/// Signal P1 (§10): below the highest gate seen, every location goes to the
/// update screen, and nothing else is reachable from it.
String? updateRequiredRedirect(String loc, bool belowMinimum) {
  if (belowMinimum) {
    return loc == AppRoutes.updateRequired ? null : AppRoutes.updateRequired;
  }
  return loc == AppRoutes.updateRequired ? AppRoutes.splash : null;
}

final routerRefreshNotifierProvider =Provider<RouterRefreshNotifier>((ref) {
  return RouterRefreshNotifier(ref);
});

/// The screens that take each other's place instead of opening one another.
const _topLevel = {
  AppRoutes.splash,
  AppRoutes.login,
  AppRoutes.home,
  AppRoutes.sessionEnded,
  AppRoutes.updateRequired,
};

/// A route on the app's one page motion.
GoRoute _page({
  required String path,
  required GoRouterWidgetBuilder builder,
}) => GoRoute(
  path: path,
  pageBuilder: (context, state) => KbPage<void>(
    key: state.pageKey,
    name: state.name ?? state.path,
    arguments: {...state.pathParameters, ...state.uri.queryParameters},
    restorationId: state.pageKey.value,
    motion: _topLevel.contains(path) ? PageMotion.fade : PageMotion.slide,
    child: Builder(builder: (context) => builder(context, state)),
  ),
);

final appRouterProvider = Provider<GoRouter>((ref) {
  final refreshNotifier = ref.read(routerRefreshNotifierProvider);
  final syncGate = SyncRouteGate();
  return GoRouter(
    navigatorKey: rootNavigatorKey,
    initialLocation: AppRoutes.splash,
    refreshListenable: refreshNotifier,
    extraCodec: _LiveExtraCodec(),
    redirect: (context, state) {
      final auth = ref.read(authProvider).valueOrNull;
      final syncStatusAsync = ref.read(encryptionSyncProvider);
      debugPrint('[RouterRedirect] location: ${state.matchedLocation}, auth: $auth, syncLoading: ${syncStatusAsync.isLoading}, syncValue: ${syncStatusAsync.valueOrNull}');
      final ended = sessionEndedRedirect(state.matchedLocation, auth);
      if (ended != null) return ended;
      final update =
          updateRequiredRedirect(state.matchedLocation, _belowMinimum(ref));
      if (update != null) return update;
      final protected = [
        AppRoutes.home, AppRoutes.profile,
        AppRoutes.friendRequests, AppRoutes.chat,
        AppRoutes.createGroup, AppRoutes.groupSettings,
        AppRoutes.settings, AppRoutes.about,
        '/starred'
      ];
      if (protected.any((p) => state.matchedLocation.startsWith(p)) &&
          auth is! AuthAuthenticated) {
        return AppRoutes.login;
      }

      return syncGate.redirect(state.matchedLocation, auth, syncStatusAsync);
    },
    routes: [
      _page(
        path: AppRoutes.splash,
        builder: (_, __) => const SplashScreen(),
      ),
      _page(
        path: AppRoutes.login,
        builder: (_, __) => const LoginScreen(),
      ),
      _page(
        path: AppRoutes.register,
        builder: (_, __) => const RegisterScreen(),
      ),
      _page(
        path: AppRoutes.forgotPassword,
        builder: (_, __) => const ForgotPasswordScreen(),
      ),
      _page(
        path: AppRoutes.confirmEmail,
        builder: (context, state) => state.extra is ConfirmEmailArgs
            ? ConfirmEmailScreen(args: state.extra! as ConfirmEmailArgs)
            : const LoginScreen(),
      ),
      _page(
        path: AppRoutes.changeEmail,
        builder: (_, __) => const ChangeEmailScreen(),
      ),
      _page(
        path: AppRoutes.home,
        builder: (_, __) => const HomeScreen(),
      ),
      _page(
        path: AppRoutes.profile,
        builder: (_, __) => const ProfileScreen(),
      ),
      _page(
        path: AppRoutes.editProfile,
        builder: (_, __) => const EditProfileScreen(),
      ),
      _page(
        path: AppRoutes.viewProfile,
        builder: (context, state) => viewProfileFromExtra(state.extra),
      ),
      _page(
        path: AppRoutes.friendRequests,
        builder: (_, __) => const FriendRequestsScreen(),
      ),
      _page(
        path: AppRoutes.settings,
        builder: (_, __) => const SettingsScreen(),
      ),
      _page(
        path: AppRoutes.appLock,
        builder: (_, __) => const AppLockSettingsScreen(),
      ),
      _page(
        path: AppRoutes.accountDeletion,
        builder: (_, __) => const DeleteAccountScreen(),
      ),
      _page(
        path: AppRoutes.about,
        builder: (_, __) => const AboutScreen(),
      ),
      _page(
        path: AppRoutes.chat,
        builder: (context, state) {
          final conv = state.extra;
          return conv is Conversation
              ? ChatScreen(conversation: conv)
              : _backToHome(context);
        },
      ),
      _page(
        path: AppRoutes.starredMessages,
        builder: (context, state) {
          final convId = state.pathParameters['conversationId']!;
          return StarredMessagesScreen(conversationId: convId);
        },
      ),
      _page(
        path: AppRoutes.mediaDocs,
        builder: (context, state) {
          final convId = state.pathParameters['conversationId']!;
          return MediaDocsScreen(conversationId: convId);
        },
      ),
      _page(
        path: AppRoutes.createGroup,
        builder: (_, __) => const CreateGroupScreen(),
      ),
      _page(
        path: AppRoutes.groupSettings,
        builder: (context, state) {
          final conv = state.extra;
          return conv is Conversation
              ? GroupSettingsScreen(conversation: conv)
              : _backToHome(context);
        },
      ),
      _page(
        path: AppRoutes.backupPinSetup,
        builder: (context, state) {
          return FutureBuilder<bool>(
            future: ref.read(encryptionServiceProvider).hasLocalPrivateKey(),
            builder: (context, snapshot) {
              final hasLocal = snapshot.data ?? true;
              return BackupPinScreen(
                mode: BackupPinMode.setup,
                isOptionalSetup: !hasLocal,
              );
            },
          );
        },
      ),
      _page(
        path: AppRoutes.backupPinRestore,
        builder: (_, __) => const BackupPinScreen(mode: BackupPinMode.restore),
      ),
      _page(
        path: AppRoutes.sessionEnded,
        builder: (_, __) => const SessionEndedScreen(),
      ),
      _page(
        path: AppRoutes.updateRequired,
        builder: (_, __) => const UpdateRequiredScreen(),
      ),
      _page(
        path: AppRoutes.ownKeyChanged,
        builder: (_, __) => const OwnKeyChangedScreen(),
      ),
      _page(
        path: AppRoutes.backupPinChange,
        builder: (_, __) => const BackupPinScreen(mode: BackupPinMode.change),
      ),
      _page(
        path: AppRoutes.historyPrompt,
        builder: (_, __) =>
            const BackupPinScreen(mode: BackupPinMode.historyPrompt),
      ),
      _page(
        path: AppRoutes.historyUnlock,
        builder: (_, __) =>
            const BackupPinScreen(mode: BackupPinMode.unlockHistory),
      ),
      _page(
        path: AppRoutes.identityRestore,
        builder: (_, __) =>
            const BackupPinScreen(mode: BackupPinMode.restore),
      ),
      _page(
        path: AppRoutes.identityPrompt,
        builder: (_, __) => const BackupPinScreen(
          mode: BackupPinMode.historyPrompt,
          required: true,
        ),
      ),
      _page(
        path: AppRoutes.googleOnboarding,
        builder: (context, state) {
          // H2: no prefill (process death) falls back to Login.
          final prefill = state.extra;
          if (prefill is! GoogleAuthResult) return const LoginScreen();
          return GoogleOnboardingScreen(
            email: prefill.email ?? '',
            displayName: prefill.displayName ?? '',
            idToken: prefill.idToken ?? '',
          );
        },
      ),
    ],
  );
});
