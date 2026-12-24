import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/local/database/app_database.dart';
import '../../../data/local/database/contact_key_store.dart'
    show kOwnKeyMismatchSetting;
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../../services/app_config_service.dart';
import '../../../services/encryption_service.dart';
import '../../../services/history_backup_service.dart';
import '../../../services/signal_providers.dart';
import 'auth_provider.dart';

enum EncryptionSyncStatus {
  keyOk,
  needsSetup,
  needsRestore,

  /// F3 E1: the server holds another key for me than this phone does.
  ownKeyChanged,
}

/// Pause between the no-key route's backup checks the server did not
/// answer (K3). Tests set it to zero.
@visibleForTesting
Duration backupCheckRetryDelay = const Duration(seconds: 2);

/// How long the route waits on the server's backup answer when the device
/// already holds a key: one read took 6–19 s on mobile data with failing TLS
/// handshakes, all of it on the splash. Tests shorten it.
@visibleForTesting
Duration backupCheckBudget = const Duration(seconds: 3);

final encryptionSyncProvider = FutureProvider<EncryptionSyncStatus>((ref) async {
  final authState = ref.watch(authProvider).valueOrNull;
  if (authState is! AuthAuthenticated) {
    return EncryptionSyncStatus.keyOk;
  }

  final user = authState.user;
  final enc = ref.read(encryptionServiceProvider);
  final db = ref.read(appDatabaseProvider);

  // 1. Check local key
  final hasLocal = await enc.hasLocalPrivateKey();
  // The identity key also counts before the date: a restore over a blanked
  // key backup (e.g. left by a test-date build) brings it back without the
  // old key, and must not loop back to Restore or offer setup.
  if (!hasLocal && (await enc.hasIdentityKey() || await _legacyDatePassed(ref))) {
    // Signal P6 (decision 2026-12-20): no old key is normal now. The
    // identity key means set up; an account with a reset key on the server
    // restores with its recovery key; only a new account sets one up.
    if (await enc.hasIdentityKey()) return EncryptionSyncStatus.keyOk;
    try {
      final identity = ref.read(identityServiceProvider);
      final row = await identity.server.own(user.id);
      // Sign-up saves the recovery key first; its start-up step makes and
      // publishes the identity while this runs. Asking for setup again would
      // make a second key that the server refuses.
      if (await enc.hasIdentityKey()) return EncryptionSyncStatus.keyOk;
      if (((row?['reset_key'] as String?) ?? '').isNotEmpty) {
        return EncryptionSyncStatus.needsRestore;
      }
      return await identity.resetPub() == null
          ? EncryptionSyncStatus.needsSetup
          : EncryptionSyncStatus.keyOk;
    } catch (_) {
      return EncryptionSyncStatus.needsRestore; // writes nothing (K3)
    }
  }
  if (!hasLocal) {
    // Reinstall or keyless new account. Unknown is not "no backup" (K3):
    // keep the splash up and re-check through a blip. If the server never
    // answers, Restore is the safe screen — it writes nothing unless the user
    // picks Start Fresh, which is also a new account's way out.
    for (var attempt = 0; attempt < 5; attempt++) {
      if (attempt > 0) await Future<void>.delayed(backupCheckRetryDelay);
      final hasBackup = await enc.tryHasPocketBaseBackup(user.id);
      if (hasBackup != null) {
        return hasBackup
            ? EncryptionSyncStatus.needsRestore
            : EncryptionSyncStatus.needsSetup;
      }
    }
    return EncryptionSyncStatus.needsRestore;
  }

  // F3 E1: sign-in saw the server's key for me differ from this phone's.
  final mismatch = await db.settingsDao.getSetting(kOwnKeyMismatchSetting);
  if (mismatch != null && mismatch.isNotEmpty) {
    return EncryptionSyncStatus.ownKeyChanged;
  }

  // 2. Local key exists. Check if backup exists on server — TRI-STATE (P6):
  // an unreachable server is "unknown", not "no backup". A local key means
  // the user can already decrypt offline; only a CONFIRMED absent backup may
  // route into the setup flow.
  // No backup on server: setup is due unless the user skipped it < 7 days ago.
  Future<bool> setupDue() async {
    final skippedStr = await db.settingsDao.getSetting('pin_backup_skipped');
    if (skippedStr != 'true') return true;
    final skippedAtStr =
        await db.settingsDao.getSetting('pin_backup_skipped_at');
    final skippedAt =
        skippedAtStr == null ? null : DateTime.tryParse(skippedAtStr);
    return skippedAt == null || DateTime.now().difference(skippedAt).inDays >= 7;
  }

  var disposed = false;
  ref.onDispose(() => disposed = true);
  final check = enc.tryHasPocketBaseBackup(user.id);
  final hasBackup = await check.timeout(backupCheckBudget, onTimeout: () {
    // Too slow: treat as unknown (Home now). A late "no backup" with setup
    // due is published as is (a re-read could be just as slow).
    check.then((late) async {
      if (late == false && await setupDue() && !disposed) {
        ref.state = const AsyncData(EncryptionSyncStatus.needsSetup);
      }
    });
    return null;
  });
  if (hasBackup == null) {
    // Offline / server down: local key stands on its own (user report
    // 2026-10-11 — offline cold start must not ask a set-up user to set up).
    // K3: once back online, re-route only if setup turns out to be due (a
    // new account registered offline); a re-run on every reconnect would
    // bounce users out of an open chat through the splash.
    _recheckOnReconnect(ref, () async {
      final backup = await enc.tryHasPocketBaseBackup(user.id);
      return backup == null ? null : !backup && await setupDue();
    });
    return EncryptionSyncStatus.keyOk;
  }
  if (hasBackup || !await setupDue()) return EncryptionSyncStatus.keyOk;
  return EncryptionSyncStatus.needsSetup;
});

/// Signal P6: the legacy deletion date has passed. A phone with no old key
/// reads the server first, since a new phone has no stored date yet.
Future<bool> _legacyDatePassed(Ref ref) async {
  try {
    final cfg = ref.read(appConfigProvider);
    await cfg.load();
    if (!cfg.legacyDatePassed) await cfg.refresh();
    return cfg.legacyDatePassed;
  } catch (_) {
    return false; // no server in widget tests
  }
}

/// Re-runs [encryptionSyncProvider] after an offline→online transition when
/// [shouldReroute] answers true (null = server still unreachable). Retries
/// through the first seconds of a reconnect, when the network is up but
/// requests still fail.
void _recheckOnReconnect(Ref ref, Future<bool?> Function() shouldReroute) {
  final Stream<bool> changes;
  try {
    changes = ref.read(connectivitySignalProvider).changes;
  } catch (_) {
    return; // no platform signal (headless test): no reconnect trigger
  }
  var disposed = false;
  late final StreamSubscription<bool> sub;
  sub = changes.where((online) => online).listen((_) async {
    for (var attempt = 0; attempt < 5 && !disposed; attempt++) {
      if (attempt > 0) await Future<void>.delayed(backupCheckRetryDelay);
      final reroute = await shouldReroute();
      if (reroute == null) continue;
      if (reroute && !disposed) ref.invalidateSelf();
      sub.cancel(); // a definite answer: no more reads on later reconnects
      return;
    }
  });
  ref.onDispose(() {
    disposed = true;
    sub.cancel();
  });
}

/// Signal P3 (§10): what Home shows for the history backup. [prompt]
/// opens the recovery-key prompt once (accounts with a `v2:` key backup);
/// [paused] is the lasting banner after "Later". [unlock] and [locked] are
/// the same pair for a phone that signed back in: its older messages need
/// the recovery key (round 2 D7).
enum HistoryBackupHome { none, prompt, paused, unlock, locked }

/// The unlock prompt opened by itself since this sign-in.
const kHistoryUnlockShown = 'history_unlock_shown';

final historyBackupHomeProvider =
    FutureProvider<HistoryBackupHome>((ref) async {
  final authState = ref.watch(authProvider).valueOrNull;
  if (authState is! AuthAuthenticated) return HistoryBackupHome.none;
  final enc = ref.read(encryptionServiceProvider);
  // Neither key: still in the restore or setup flow. After the legacy
  // deletion date only the identity key is left.
  if (!await enc.hasLocalPrivateKey() && !await enc.hasIdentityKey()) {
    return HistoryBackupHome.none;
  }
  final backup = ref.read(historyBackupServiceProvider);
  final db = ref.read(appDatabaseProvider);
  if (!await backup.needsKey()) {
    if (!await backup.restoreOwed()) return HistoryBackupHome.none;
    return await db.settingsDao.getSetting(kHistoryUnlockShown) == null
        ? HistoryBackupHome.unlock
        : HistoryBackupHome.locked;
  }
  if (await db.settingsDao.getSetting(kHistoryPausedSetting) != null ||
      await db.settingsDao.getSetting(kHistoryPromptShown) != null) {
    return HistoryBackupHome.paused;
  }
  // Accounts with a PIN backup or none get today's setup banners instead.
  return await enc.tryGetBackupKind(authState.user.id) == BackupKind.current
      ? HistoryBackupHome.prompt
      : HistoryBackupHome.none;
});

/// The "set up a backup" Home banner: the server answers that this account
/// has no backup at all.
final showBackupBannerProvider = FutureProvider<bool>((ref) =>
    _backupBannerDue(ref, BackupKind.none, 'backup_reminder_dismissed_at'));

/// B4: the "get a recovery key" Home banner for a phone still backed up
/// with a legacy 6-digit PIN. Its own 7-day dismissal (decision 12).
final showBackupUpgradeBannerProvider = FutureProvider<bool>((ref) =>
    _backupBannerDue(ref, BackupKind.legacy, 'backup_upgrade_dismissed_at'));

Future<bool> _backupBannerDue(
    Ref ref, BackupKind kind, String dismissedAtKey) async {
  final authState = ref.watch(authProvider).valueOrNull;
  if (authState is! AuthAuthenticated) return false;
  final user = authState.user;
  final enc = ref.read(encryptionServiceProvider);
  final db = ref.read(appDatabaseProvider);

  // Neither key: they are in the restore/setup flow anyway, so no banner.
  // With only the identity key (after the legacy deletion date), a reset key
  // kept here is a recovery key that may not have reached the server yet.
  if (!await enc.hasLocalPrivateKey() &&
      (!await enc.hasIdentityKey() ||
          await ref.read(identityServiceProvider).resetPub() != null)) {
    return false;
  }

  // P6: tri-state — an offline check is unknown (null), and nagging a user
  // to back up a key that is very likely already backed up (server just
  // unreachable) is the same conflation that broke the cold-start route.
  if (await enc.tryGetBackupKind(user.id) != kind) return false;

  // Check if they dismissed the reminder within the last 7 days
  final dismissedAtStr = await db.settingsDao.getSetting(dismissedAtKey);
  if (dismissedAtStr != null) {
    final dismissedAt = DateTime.tryParse(dismissedAtStr);
    if (dismissedAt != null) {
      final difference = DateTime.now().difference(dismissedAt).inDays;
      if (difference < 7) {
        return false; // dismissed within 7 days
      }
    }
  }

  return true;
}
