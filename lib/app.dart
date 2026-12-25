import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/constants/app_constants.dart';
import 'core/decrypt/body_cache.dart';
import 'core/network/pocketbase_client.dart';
import 'core/theme/app_theme.dart';
import 'core/theme/tokens.dart';
import 'core/router/app_router.dart';
import 'features/auth/providers/auth_provider.dart';
import 'features/app_lock/app_lock_controller.dart';
import 'features/app_lock/lock_overlay.dart';
import 'features/settings/providers/font_provider.dart';
import 'features/settings/providers/theme_provider.dart';
import 'infrastructure/repositories/message_repository_impl.dart';
import 'services/fcm_service.dart';
import 'services/history_backup_service.dart';
import 'services/presence_service.dart';
import 'services/sending_service.dart';
import 'services/share_in_service.dart';

/// B (2026-10-14): which lifecycle signal purges the decrypted-body cache.
///
/// `paused` = HOME / Recents / screen-off — the app is genuinely in the
/// background, so spec §3 / amendment 6's intent (never show plaintext in
/// task switcher, never keep it after HOME) holds. `inactive` fires for the
/// notification shade and split-screen peek while the app is STILL VISIBLE
/// — purging there made every shade pull flash locks over live messages.
/// `detached` keeps the historical no-purge branch (process is dying).
@visibleForTesting
bool bodyCachePurgeSignal(AppLifecycleState state) =>
    state == AppLifecycleState.paused;

class KuchBhiApp extends ConsumerStatefulWidget {
  const KuchBhiApp({super.key});

  @override
  ConsumerState<KuchBhiApp> createState() => _KuchBhiAppState();
}

class _KuchBhiAppState extends ConsumerState<KuchBhiApp>
    with WidgetsBindingObserver {
  /// F2b: when focus was first lost (stamp on the FIRST non-resumed signal).
  /// Passed to resyncOnResume so a <60s return takes the light path — one
  /// aggregate delta query instead of the all-conversation backfill scan.
  DateTime? _backgroundedAt;

  /// Read once: `ref` is unusable inside dispose().
  late final PresenceService _presence;
  bool _onlineQueued = false;

  /// F5: online only after unlock, and once, however many resumes came
  /// while locked.
  void _goOnlineWhenUnlocked() {
    if (_onlineQueued) return;
    _onlineQueued = true;
    ref.read(appLockProvider.notifier).whenUnlocked().then((_) {
      _onlineQueued = false;
      if (mounted) _presence.goOnline();
    });
  }

  @override
  void initState() {
    super.initState();
    _presence = ref.read(presenceServiceProvider);
    // Session-ended D-1: any 401 asks the server once whether the login died.
    ref.read(pocketbaseClientProvider).onUnauthorized =
        () => ref.read(authProvider.notifier).checkSession();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _goOnlineWhenUnlocked();
      // Cold start: the lifecycle `resumed` event does NOT fire when the
      // app is launched from killed — without this, messages received while
      // the app was closed are never fetched on open, so the home badge
      // stays stale (item-4 fail). Deltas are cursor-cheap; this is the
      // cold-start twin of the resumed handler below.
      ref.read(messageRepositoryProvider).resyncOnResume();
      ref.read(authProvider.notifier).refreshSessionThrottled();
      ref.read(shareInServiceProvider).start(); // 12.1 B1
      ref.read(sendingMonitorProvider); // D8: watches from here on
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Best-effort offline update — the server-side cron (every 5 min)
    // handles cases where this call doesn't complete before the OS kills
    // the process (e.g. swipe-away from recents).
    _presence.goOffline();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final presence = ref.read(presenceServiceProvider);
    final now = DateTime.now();
    switch (state) {
      case AppLifecycleState.resumed:
        ref.read(appLockProvider.notifier).onResumed(now);
        ref.read(sendingMonitorProvider).onAppSeen();
        // App foregrounded — re-establish online status.
        // The active ChatScreen (if any) will call enterChat() itself
        // via its own WidgetsBindingObserver.
        _goOnlineWhenUnlocked();
        // Android suspends the SSE socket while backgrounded and events in
        // that window are silently lost. Reconnect + backfill — a short
        // away (<60s) takes the light delta path, null/long the full one.
        final awayFor = _backgroundedAt == null
            ? null
            : DateTime.now().difference(_backgroundedAt!);
        _backgroundedAt = null;
        ref.read(messageRepositoryProvider).resyncOnResume(awayFor: awayFor);
        // Throttled login refresh (with the cold-start one above; never on
        // navigation). A refused refresh shows Sign in again.
        ref.read(authProvider.notifier).refreshSessionThrottled();
        // Signal P3 (§6): hourly history-backup uploads while in front.
        ref.read(historyBackupServiceProvider).start();
      case AppLifecycleState.hidden:
        ref.read(appLockProvider.notifier).onHidden(now);
        ref.read(sendingMonitorProvider).onAppLeft();
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
        // App backgrounded or about to be killed.
        // goOffline() also clears current_chat and typing_in.
        _backgroundedAt ??= DateTime.now(); // first signal wins (F2b)
        presence.goOffline();
        // Spec §3 / amendment 6: purge decrypted bodies — but only on a
        // signal that actually means background (B, 2026-10-14). The
        // notification shade / split-screen peek emit `inactive` too;
        // purging there re-decrypted every visible message on each shade
        // pull (the recurring "locks flash"). `ready` rows safely
        // re-decrypt on the next provider read (spec §8).
        if (bodyCachePurgeSignal(state)) {
          bodyCache.clear();
          // Signal P3 (§6): going to the background uploads the queue.
          final backup = ref.read(historyBackupServiceProvider)..stop();
          unawaited(backup.upload());
        }
      case AppLifecycleState.detached:
        presence.goOffline();
    }
  }

  @override
  Widget build(BuildContext context) {
    // A1: sign-out's clearSession deletes app_lock; forget the cached entry
    // so the old PIN can't lock or be re-saved under the next account.
    ref.listen(authProvider, (_, next) {
      if (next.valueOrNull is AuthUnauthenticated) {
        ref.read(appLockProvider.notifier).readConfig();
      }
    });
    // "Hide names" also counts for what is in the notification shade already.
    ref.listen(
      appLockProvider.select((lock) => lock.config?.hideNames ?? false),
      (_, _) => unawaited(FcmService.redrawNotifications()),
    );
    final router = ref.watch(appRouterProvider);
    final themeMode = ref.watch(themeModeProvider).valueOrNull ??
        AppThemeMode.system;
    final fontFamily =
        (ref.watch(fontFamilyProvider).valueOrNull ?? AppFont.system)
            .fontFamily;

    final darkTheme = warmPopDark(
      amoled: ref.watch(blackThemeProvider).valueOrNull ?? false,
      fontFamily: fontFamily,
    );

    final flutterThemeMode = switch (themeMode) {
      AppThemeMode.system => ThemeMode.system,
      AppThemeMode.light  => ThemeMode.light,
      AppThemeMode.dark   => ThemeMode.dark,
    };

    return MaterialApp.router(
      title:                     AppConstants.appName,
      debugShowCheckedModeBanner: false,
      theme:       warmPopLight(fontFamily: fontFamily),
      darkTheme:   darkTheme,
      themeMode:   flutterThemeMode,
      // C2: theme change cross-fades the whole app.
      themeAnimationDuration: WarmPopTokens.motionBase,
      themeAnimationCurve:    WarmPopTokens.curveMove,
      routerConfig: router,
      // C5: both pages are part-transparent halfway through a page change.
      // Without this the black window showed through: a grey flash.
      // The system bars follow the theme on every page that says nothing, or
      // the viewer's white icons stay on after it.
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: systemBarsFor(Theme.of(context).brightness),
        child: ColoredBox(
          color: context.t.bg,
          child: LockOverlay(child: child!),
        ),
      ),
    );
  }
}
