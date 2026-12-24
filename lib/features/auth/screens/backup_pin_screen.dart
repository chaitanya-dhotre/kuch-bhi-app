import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/router/app_router.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/recovery_key.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_dialog.dart';
import '../../../core/widgets/app_field.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/widgets/section_header.dart';
import '../../../data/local/database/app_database.dart';
import '../../../domain/repositories/message_repository.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../../infrastructure/repositories/message_repository_impl.dart';
import '../../../services/app_config_service.dart';
import '../../../services/encryption_service.dart';
import '../../../services/history_backup_service.dart';
import '../../../services/signal_providers.dart';
import '../../app_lock/app_lock_controller.dart';
import '../../mascot/capy.dart';
import '../../mascot/capy_speech.dart';
import '../../settings/widgets/font_choice_group.dart';
import '../../settings/widgets/notifications_status_row.dart';
import '../../settings/widgets/theme_mode_group.dart';
import '../providers/auth_provider.dart';
import '../providers/encryption_sync_provider.dart';
import '../widgets/auth_text_field.dart';
import '../widgets/auth_ui.dart';

/// [unlockHistory]: signed back in on the same phone, so only the history
/// backup's keys are missing (round 2 D7).
enum BackupPinMode { setup, restore, change, historyPrompt, unlockHistory }

/// High-level restore steps. Drives the loading overlay message + icon so
/// the user gets continuous feedback during restore (which can take
/// 1–3 minutes re-paging the full encrypted history).
enum RestorePhase {
  idle,
  deriving, // Opening the key backup (PBKDF2 for a legacy PIN)
  openingBackup, // Downloading and opening the history backup's chunks
  finalisingKey, // Saving decrypted key to secure storage
  fetchingConvs, // Re-downloading the conversation list
  downloadingMsgs, // Paging through all messages across conversations
  decrypting, // AES-GCM decrypt of every message ciphertext
  waitingForNetwork, // Offline mid-download; carries on when back (R1)
  ready, // All done, transitioning to home
}

extension _RestorePhaseCopy on RestorePhase {
  /// Human-readable message shown below the spinner.
  String get message {
    switch (this) {
      case RestorePhase.idle:
        return '';
      case RestorePhase.deriving:
        return 'Checking your key…';
      case RestorePhase.openingBackup:
        return 'Opening your history backup…';
      case RestorePhase.finalisingKey:
        return 'Unlocking your account…';
      case RestorePhase.fetchingConvs:
        return 'Loading your chats…';
      case RestorePhase.downloadingMsgs:
        return 'Downloading messages…';
      case RestorePhase.decrypting:
        return 'Unlocking your messages…';
      case RestorePhase.waitingForNetwork:
        return "You're offline.";
      case RestorePhase.ready:
        return 'Almost there…';
    }
  }
}

// E1 copy. Detail goes to debugPrint only, never into these.
const kMalformedKeyCopy =
    'A recovery key has 25 letters and numbers. Check that you have all of it.';
const kKeyMismatchCopy =
    'That\'s not the key on the last screen. Tap "Show the key again" and copy it.';
const kWrongSecretCopy =
    "That doesn't match your backup. Check for typos and try again.";
const kNoBackupCopy =
    'This account has no backup to restore. Tap "I lost it" to start fresh.';
const kUnsupportedBackupCopy =
    'This backup was made by a newer version of Kuch Bhi. Update the app, then try again.';

/// E1: what a failed save, restore or Start Fresh says.
String backupErrorCopy(
  Object error, {
  bool restoring = false,
  bool startingFresh = false,
}) {
  if (error is KeyMismatchException) {
    return 'Your account has since been set up on another phone, so nothing was changed.';
  }
  if (startingFresh) {
    return "Couldn't start fresh. Check your connection and try again.";
  }
  if (isUnreachableError(error)) {
    return "Can't reach the server. Check your connection and try again.";
  }
  return restoring
      ? "Couldn't restore your messages. Try again."
      : "Couldn't save your backup. Try again.";
}

class BackupPinScreen extends ConsumerStatefulWidget {
  const BackupPinScreen({
    super.key,
    required this.mode,
    this.isOptionalSetup = false,
    this.required = false,
  });

  final BackupPinMode mode;
  final bool isOptionalSetup;

  /// Signal P4 (§10): switch day and sign-up need the recovery key, so the
  /// prompt has no "Later".
  final bool required;

  @override
  ConsumerState<BackupPinScreen> createState() => _BackupPinScreenState();
}

/// entry = restore's field, change's intro or the history prompt; current
/// = change's "Type your current recovery key" (signal P3, `v2:` accounts);
/// key → check wherever a recovery key is made (setup, Start Fresh, change,
/// upgrade, a new key without the current one).
enum _Step { entry, current, key, check }

class _BackupPinScreenState extends ConsumerState<BackupPinScreen> {
  late _Step _step = widget.mode == BackupPinMode.setup
      ? _Step.key
      : _Step.entry;

  /// C4: the canonical recovery key lives only here until it is saved:
  /// never logged, stored or routed. Leaving the screen drops it.
  late String? _recoveryKey = widget.mode == BackupPinMode.setup
      ? generateRecoveryKey()
      : null;
  bool _isStartingFresh = false;

  /// B2: a legacy PIN just unlocked the backup; the history sync waits.
  bool _upgrading = false;

  /// Signal P3 (§7): change mode is still asking the server whether this
  /// account has a recovery key (a `v2:` backup).
  bool _kindLoading = false;

  /// §7 without the current key: the owner confirmed it's them, and the
  /// old history epoch is deleted as soon as the new key is saved.
  bool _noCurrentKey = false;
  bool _isLoading = false;
  bool _savingBackup = false;
  bool _obscured = false;
  String? _fieldError;
  String? _cardError;

  // ── Progress (restore mode only) ──────────────────────────────
  // Drives the loading overlay's message and animated icon so the user has
  // continuous feedback instead of a static "Processing key derivation…"
  // string for the entire restore workflow.
  RestorePhase _restorePhase = RestorePhase.idle;

  /// How much of the history backup is open, 0–1 (0 = none, or no backup).
  double _backupOpened = 0;
  int _convIndex = 0;
  int _convTotal = 0;
  int _msgCurrent = 0;
  int _msgTotal = 0;
  int _chatsLeft = 0;
  DateTime? _restoreStartedAt;
  // History-sync S4: download progress paints at most every 100 ms; the
  // latest event waits in [_pendingProgress] until the timer fires.
  Timer? _progressTimer;
  HistorySyncProgress? _pendingProgress;

  final _restoreInput = TextEditingController();
  final _restoreFocus = FocusNode();
  final _checkInput = TextEditingController();
  final _checkFocus = FocusNode();
  final _usernameHint = TextEditingController();

  bool get _isPrompt =>
      widget.mode == BackupPinMode.historyPrompt ||
      widget.mode == BackupPinMode.unlockHistory;
  bool get _online => ref.read(isOnlineProvider).valueOrNull ?? true;
  bool get _matches =>
      _recoveryKey != null &&
      parseRecoveryKey(_checkInput.text) == _recoveryKey;

  @override
  void initState() {
    super.initState();
    if (widget.mode == BackupPinMode.change) {
      _kindLoading = true;
      unawaited(_loadKind());
    }
    if (widget.mode == BackupPinMode.restore) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _restoreFocus.requestFocus(),
      );
    }
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _restoreInput.dispose();
    _restoreFocus.dispose();
    _checkInput.dispose();
    _checkFocus.dispose();
    _usernameHint.dispose();
    super.dispose();
  }

  /// Signal P3 (§7): a `v2:` account types its current key first; a PIN
  /// backup (or none) keeps today's upgrade. Unknown (offline) asks too.
  Future<void> _loadKind() async {
    BackupKind? kind;
    try {
      final auth = await ref.read(authProvider.future);
      if (auth is AuthAuthenticated) {
        kind = await ref
            .read(encryptionServiceProvider)
            .tryGetBackupKind(auth.user.id);
      }
    } catch (e) {
      debugPrint('[Backup] kind check failed: ${e.runtimeType}');
    }
    if (!mounted) return;
    setState(() {
      _kindLoading = false;
      if (kind != BackupKind.legacy && kind != BackupKind.none) {
        _step = _Step.current;
      }
    });
  }

  /// The prompt's and change mode's check: the typed key must open the key
  /// backup. Nothing is changed.
  Future<String?> _checkTypedKey() async {
    if (_isLoading || !_online) return null;
    final key = parseRecoveryKey(_restoreInput.text);
    if (key == null) {
      setState(() => _fieldError = kMalformedKeyCopy);
      _restoreFocus.requestFocus();
      return null;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _isLoading = true;
      _fieldError = null;
      _cardError = null;
    });
    bool ok;
    try {
      ok = await ref.read(encryptionServiceProvider).checkCurrentRecoveryKey(key);
    } catch (e) {
      debugPrint('[Backup] key check failed: ${e.runtimeType}');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _cardError = backupErrorCopy(e);
        });
      }
      return null;
    }
    if (!mounted) return null;
    setState(() => _isLoading = false);
    if (!ok) {
      setState(() => _fieldError = kWrongSecretCopy);
      _restoreFocus.requestFocus();
      return null;
    }
    // D-22 / M4: never offered to a password manager; the field forgets it.
    TextInput.finishAutofillContext(shouldSave: false);
    _restoreInput.clear();
    return key;
  }

  /// Prompt mode: the typed key turns history backup on.
  Future<void> _turnOnHistory() async {
    var key = await _checkTypedKey();
    if (key == null || !mounted) return;
    setState(() => _isLoading = true);
    final HistoryBackupService backup;
    try {
      backup = ref.read(historyBackupServiceProvider);
      await backup.setRecoveryKey(key);
    } catch (e) {
      debugPrint('[Backup] history key failed: ${e.runtimeType}');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _cardError = backupErrorCopy(e);
        });
      }
      return;
    }
    key = null; // its last P3 use is done (§5)
    unawaited(backup.upload());
    // Signal P4 (§10): switch day or sign-up was waiting for this key.
    unawaited(ref.read(identityServiceProvider).startUp());
    ref.invalidate(historyBackupHomeProvider);
    if (!mounted) return;
    showToast(context, 'History backup is on.');
    _leave();
  }

  /// Change mode, `v2:` account: the current key checks out.
  Future<void> _checkCurrent() async {
    final key = await _checkTypedKey();
    if (key == null || !mounted) return;
    _currentKey = key; // signs the `change` publish at save (§7 step 2)
    setState(() => _step = _Step.entry);
  }

  /// The checked current recovery key (change mode), until the save.
  String? _currentKey;

  /// Unlock mode (round 2 D7): the key pair and the identity never left this
  /// phone, so only the history backup is opened and nothing is published.
  Future<void> _unlockHistory() async {
    _restorePhase = RestorePhase.deriving;
    _restoreStartedAt = DateTime.now();
    final key = await _checkTypedKey();
    if (key == null || !mounted) return;
    setState(() => _isLoading = true);
    final error = await _restoreHistoryBackup(key, newPhone: false);
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _isLoading = false;
        _cardError = backupErrorCopy(error, restoring: true);
      });
      return;
    }
    ref.invalidate(historyBackupHomeProvider);
    return _restoreHistory();
  }

  /// "Later": the prompt goes; a lasting banner stays until it's done.
  Future<void> _later() async {
    if (widget.mode == BackupPinMode.unlockHistory) return _leave();
    await ref
        .read(appDatabaseProvider)
        .settingsDao
        .setSetting(kHistoryPausedSetting, 'true');
    ref.invalidate(historyBackupHomeProvider);
    if (mounted) _leave();
  }

  void _leave() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.home);
    }
  }

  /// §7 without the current key: the app lock (or Android's screen lock)
  /// confirms it's the owner, then a new key is made. Before a reset key
  /// exists (all of P3) nothing on the server needs the lost key.
  Future<void> _noKey() async {
    final locked = await ref.read(historyBackupServiceProvider).restoreOwed();
    if (!mounted) return;
    final ok = await showConfirmDialog(
      context: context,
      title: 'Make a new recovery key?',
      body: locked
          ? kNewKeyLockedBody
          : 'Your old recovery key stops working, and your history backup '
                'starts again under the new one. Your messages stay on this '
                'phone.',
      confirmLabel: 'Make a new key',
    );
    if (!ok || !mounted) return;
    final owner = await ref.read(appLockProvider.notifier).confirmOwner();
    if (!owner || !mounted) return;
    _noCurrentKey = true;
    _restoreInput.clear();
    _newKey();
  }

  /// Decision 11: a key is never shown twice; every visit makes a new one.
  void _newKey() => setState(() {
    _recoveryKey = generateRecoveryKey();
    _checkInput.clear();
    _fieldError = null;
    _cardError = null;
    _step = _Step.key;
  });

  void _toCheck() {
    final auth = ref.read(authProvider).valueOrNull;
    _usernameHint.text = auth is AuthAuthenticated ? auth.user.email : '';
    setState(() {
      _fieldError = null;
      _cardError = null;
      _step = _Step.check;
    });
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _checkFocus.requestFocus(),
    );
  }

  /// Android side in MainActivity: a sensitive-flagged copy and a real clear.
  static const _clipboard = MethodChannel('kuch_bhi/clipboard');

  /// C7: flagged sensitive so keyboard clipboard histories (Gboard, Samsung)
  /// don't keep the key. Plain copy where the channel doesn't exist.
  Future<void> _copyKey() async {
    final text = formatRecoveryKey(_recoveryKey!);
    try {
      await _clipboard.invokeMethod('copySensitive', {'text': text});
    } on MissingPluginException {
      await Clipboard.setData(ClipboardData(text: text));
    }
    if (mounted) showToast(context, 'Recovery key copied.');
  }

  /// C7: a saved key shouldn't linger on the clipboard.
  /// shortcut: keyboard histories keep their own copy (device check
  /// 2026-10-31: Gboard keeps it masked as dots, Samsung Keyboard ignores the
  /// flag and shows it); no Android API deletes those entries.
  Future<void> _clearClipboard(String key) async {
    try {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      if (parseRecoveryKey(clip?.text ?? '') != key) return;
      try {
        await _clipboard.invokeMethod('clear');
      } on MissingPluginException {
        await Clipboard.setData(const ClipboardData(text: ''));
      }
    } catch (e) {
      debugPrint('[Backup] clipboard clear failed: $e');
    }
  }

  void _onCheckChanged(String value) {
    final parsed = parseRecoveryKey(value);
    setState(() {
      _cardError = null;
      _fieldError = parsed != null && parsed != _recoveryKey
          ? kKeyMismatchCopy
          : null;
    });
  }

  Future<void> _save() async {
    final key = _recoveryKey;
    if (key == null || _isLoading || !_online) return;
    if (!_matches) {
      setState(() => _fieldError = kKeyMismatchCopy);
      _checkFocus.requestFocus();
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _isLoading = true;
      _savingBackup = true;
      _cardError = null;
      _restoreStartedAt = DateTime.now();
    });

    final enc = ref.read(encryptionServiceProvider);
    final identity = ref.read(identityServiceProvider);
    try {
      final current = _currentKey;
      // Round 2 D7: older messages are still locked here and only the current
      // key opens them, so they come back before the key changes.
      if (current != null &&
          await ref.read(historyBackupServiceProvider).restoreOwed()) {
        await ref.read(historyBackupServiceProvider).restore(current);
        unawaited(
          ref
              .read(messageRepositoryProvider)
              .syncAllHistory(net: ref.read(connectivitySignalProvider)),
        );
      }
      // Signal P4 (§7 step 2): with the current key, the server's reset key
      // moves first, so a failed publish changes nothing here.
      if (current != null && await identity.hasServerResetKey()) {
        await identity.changeResetKey(current, key);
      }
      _currentKey = null; // its last use is done
      if (_isStartingFresh) {
        // B8: the new key pair is made only now, after the key was checked.
        await enc.generateAndBackupNewKey(key);
        // P4 open items (2026-12-16): a new identity goes out as `forced`
        // once the operator unlocks it.
        await identity.startFresh();
      } else if (widget.mode == BackupPinMode.setup) {
        await enc.backupOrCreateKey(key);
      } else {
        // Change and upgrade re-wrap the device key; never a restore (B5).
        await enc.backupPrivateKey(key);
      }
    } catch (e) {
      debugPrint('[Backup] save failed: $e');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _savingBackup = false;
          _cardError = backupErrorCopy(e, startingFresh: _isStartingFresh);
        });
      }
      return;
    }

    // backupOrCreateKey writes nothing when another phone backed up first;
    // then the router re-routes and nothing should claim a saved key.
    // Signal P6: after the legacy deletion date no old key is made at all.
    final saved = widget.mode != BackupPinMode.setup ||
        _isStartingFresh ||
        _legacyDatePassed() ||
        await enc.hasLocalPrivateKey();
    // D-22: the key is no longer offered to the password manager.
    TextInput.finishAutofillContext(shouldSave: false);
    if (saved) {
      await _clearClipboard(key);
      // Signal P3 (§7): the history backup follows the new key in a new
      // epoch. With the current key the old epoch goes once the new one is
      // up; without it (before a reset key exists) at once.
      try {
        final backup = ref.read(historyBackupServiceProvider);
        // §7: once a reset key is on the server, a change without the
        // current key waits for the operator and keeps the old epoch.
        final needsOperator =
            _noCurrentKey && await identity.hasServerResetKey();
        await backup.setRecoveryKey(
          key,
          deleteOld: !_noCurrentKey || needsOperator,
          deleteOldNow: _noCurrentKey && !needsOperator,
        );
        // The key that opens the older messages is lost: stop asking for it.
        if (_noCurrentKey || _isStartingFresh) await backup.settleRestore();
        unawaited(backup.upload());
        if (needsOperator && mounted) {
          showToast(context, kAskOperatorNewRecoveryKey);
        }
        unawaited(identity.startUp()); // switch day / sign-up if waiting
      } catch (e) {
        debugPrint('[Backup] history key failed: ${e.runtimeType}');
      }
      ref.invalidate(historyBackupHomeProvider);
    }
    _recoveryKey = null; // M4: its last use is done
    _checkInput.clear();
    ref.invalidate(showBackupBannerProvider);
    ref.invalidate(showBackupUpgradeBannerProvider);
    if (!mounted) return;
    if (_upgrading) {
      showToast(context, 'Recovery key saved.');
      return _restoreHistory();
    }
    if (widget.mode == BackupPinMode.change) {
      showToast(context, 'New recovery key saved.');
      context.pop();
      return;
    }
    if (_isPrompt) {
      showToast(context, 'History backup is on.');
      _leave();
      return;
    }
    ref.invalidate(encryptionSyncProvider);
    if (saved) showToast(context, 'Backup is on.');
    context.go(AppRoutes.home);
  }

  Future<void> _restore() async {
    if (_isLoading || !_online) return;
    final input = _restoreInput.text.trim();
    // C6: a legacy 6-digit PIN or a whole recovery key, checked before any
    // server call.
    if (!RegExp(r'^\d{6}$').hasMatch(input) &&
        parseRecoveryKey(input) == null) {
      setState(() => _fieldError = kMalformedKeyCopy);
      _restoreFocus.requestFocus();
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _isLoading = true;
      _fieldError = null;
      _cardError = null;
      _restoreStartedAt = DateTime.now();
      _restorePhase = RestorePhase.deriving;
    });

    final RestoreResult result;
    try {
      result = await ref
          .read(encryptionServiceProvider)
          .restorePrivateKey(input);
    } catch (e) {
      debugPrint('[Restore] restore failed: $e');
      if (mounted) {
        setState(() {
          _isLoading = false;
          _restorePhase = RestorePhase.idle;
          _cardError = backupErrorCopy(e, restoring: true);
        });
      }
      return;
    }
    if (!mounted) return;
    if (result == RestoreResult.restored) {
      // Signal P3 (§6): the same typed key opens the history backup, then
      // it is forgotten (§5).
      final rk = parseRecoveryKey(input);
      if (rk != null) await _restoreHistoryBackup(rk);
      _restoreInput.clear();
      TextInput.finishAutofillContext(shouldSave: false);
      if (!mounted) return;
      return _restoreHistory();
    }

    setState(() {
      _isLoading = false;
      _restorePhase = RestorePhase.idle;
    });
    switch (result) {
      case RestoreResult.restoredLegacy:
        // B2: the key is on the device; offer a recovery key before the sync.
        _upgrading = true;
        _restoreInput.clear(); // the PIN has done its job
        _newKey();
      case RestoreResult.wrongSecret:
        setState(() => _fieldError = kWrongSecretCopy);
        _restoreFocus.requestFocus();
      case RestoreResult.noBackup:
        setState(() => _cardError = kNoBackupCopy);
      case RestoreResult.unsupported:
        setState(() => _cardError = kUnsupportedBackupCopy);
      case RestoreResult.restored:
        break;
    }
  }

  /// Signal P6: the legacy deletion date has passed (false where the app
  /// config can't be built, as in widget tests without a server).
  bool _legacyDatePassed() {
    try {
      return ref.read(appConfigProvider).legacyDatePassed;
    } catch (_) {
      return false;
    }
  }

  /// Signal P4 (§8 reset): a new phone publishes its new identity, signed
  /// with the reset key the typed recovery key gives (one typing, three
  /// uses, §5). Offline or refused: the next start retries through the
  /// self-check, which asks for the operator if it can't.
  Future<void> _publishReset(String key) async {
    try {
      await ref.read(identityServiceProvider).publishReset(key);
    } catch (e) {
      debugPrint('[Restore] reset publish failed: $e');
    }
  }

  /// Null, or what stopped it. [newPhone]: also publish the new identity.
  Future<Object?> _restoreHistoryBackup(
    String key, {
    bool newPhone = true,
  }) async {
    final HistoryBackupService backup;
    final HistoryRestoreReport report;
    // The key is accepted: the capybara tosses it and the bar comes in.
    setState(() => _restorePhase = RestorePhase.openingBackup);
    try {
      backup = ref.read(historyBackupServiceProvider);
      report = await backup.restore(
        key,
        onProgress: (f) {
          if (mounted) setState(() => _backupOpened = f);
        },
      );
    } catch (e) {
      // History sync still brings every pre-switch row back.
      debugPrint('[Restore] history backup failed: ${e.runtimeType}');
      if (newPhone) await _publishReset(key);
      return e;
    }
    if (newPhone) await _publishReset(key);
    debugPrint('[Restore] history backup: ${report.messages} keys, '
        '${report.unopenable.length} epochs not opened');
    if (report.unopenable.isNotEmpty && mounted) {
      final delete = await showConfirmDialog(
        context: context,
        title: kUnopenableBackupTitle,
        body: kUnopenableBackupBody,
        confirmLabel: 'Delete',
        destructive: true,
      );
      if (delete) {
        try {
          await backup.deleteEpochs(report.unopenable.keys);
        } catch (e) {
          debugPrint('[Restore] delete failed: ${e.runtimeType}');
        }
      }
    }
    return null;
  }

  /// The restore continuation: re-download + decrypt the full history now
  /// that the private key is restored (~1-3 min), then Home.
  void _applyProgress(HistorySyncProgress p) {
    setState(() {
      _restorePhase = RestorePhase.downloadingMsgs;
      _convIndex = p.conversationIndex ?? _convIndex;
      _convTotal = p.conversationCount ?? _convTotal;
      _msgCurrent = p.messageCurrent ?? _msgCurrent;
      _msgTotal = p.messageTotal ?? _msgTotal;
      // Once we start downloading, the next phase is
      // decrypting — flip to it for visual variety so the
      // user sees movement.
      if (_msgTotal > 0 &&
          _msgCurrent / _msgTotal >= 0.2 &&
          _restorePhase != RestorePhase.decrypting) {
        _restorePhase = RestorePhase.decrypting;
      }
    });
    _progressTimer = Timer(const Duration(milliseconds: 100), () {
      _progressTimer = null;
      final next = _pendingProgress;
      _pendingProgress = null;
      if (next != null && mounted) _applyProgress(next);
    });
  }

  Future<void> _restoreHistory() async {
    // `ref` dies with the screen; the sync and its router re-check do not.
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() {
      _isLoading = true;
      _savingBackup = false;
      _restorePhase = RestorePhase.finalisingKey;
    });
    try {
      setState(() => _restorePhase = RestorePhase.fetchingConvs);
      await ref
          .read(messageRepositoryProvider)
          .syncAllHistory(
            net: ref.read(connectivitySignalProvider),
            onProgress: (p) {
              // The sync outlives the screen if a redirect or back pops it.
              if (!mounted) return;
              switch (p.phase) {
                case HistorySyncPhase.fetchingConversations:
                  if (_restorePhase != RestorePhase.fetchingConvs) {
                    setState(() => _restorePhase = RestorePhase.fetchingConvs);
                  }
                  break;
                case HistorySyncPhase.downloadingMessages:
                  if (_progressTimer != null) {
                    _pendingProgress = p;
                  } else {
                    _applyProgress(p);
                  }
                  break;
                case HistorySyncPhase.finalisingConversation:
                  // Keep showing "decrypting…" until all conversations done.
                  break;
                case HistorySyncPhase.waitingForNetwork:
                  // A queued download paint must not overwrite the pause.
                  _progressTimer?.cancel();
                  _progressTimer = null;
                  _pendingProgress = null;
                  setState(() {
                    _restorePhase = RestorePhase.waitingForNetwork;
                    _chatsLeft = p.chatsLeft ?? 0;
                  });
                  break;
                case HistorySyncPhase.complete:
                  _progressTimer?.cancel();
                  _progressTimer = null;
                  _pendingProgress = null;
                  setState(() => _restorePhase = RestorePhase.ready);
                  break;
              }
            },
          );
    } catch (e) {
      debugPrint('[Restore] history sync failed: $e');
    }
    // Everything is in. The capybara celebrates before Home takes over; the
    // re-check below may already leave the page.
    if (mounted &&
        _restorePhase == RestorePhase.ready &&
        !MediaQuery.disableAnimationsOf(context)) {
      await Future<void>.delayed(kCapyCelebration);
    }
    container.invalidate(encryptionSyncProvider);
    if (mounted) {
      context.go(AppRoutes.home);
    }
  }

  Future<void> _lostIt() async {
    final ok = await showConfirmDialog(
      context: context,
      title: 'Start fresh?',
      body:
          "Without your recovery key, your old messages can't be opened.\n\n"
          'If you start fresh, they stay locked for good. Before you can chat '
          'again, Chaitanya has to approve it, and each friend has to check '
          'your new security code with you in person or on a video call.',
      confirmLabel: 'Start fresh',
      confirmIcon: AppIcons.warning,
      destructive: true,
    );
    if (!ok || !mounted) return;
    _isStartingFresh = true;
    _newKey();
  }

  @override
  Widget build(BuildContext context) {
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final change = widget.mode == BackupPinMode.change;
    final back = switch (_step) {
      _Step.check => _Step.key,
      _Step.key when _isStartingFresh => _Step.entry,
      _ => null,
    };

    final children = switch (_step) {
      _ when _kindLoading => const [SizedBox(height: 48)], // a brief check
      _Step.current => _currentForm(online),
      _Step.entry when change => _changeIntro(),
      _Step.entry when _isPrompt => _promptForm(online),
      _Step.entry => _restoreForm(online),
      _Step.key => _keyStep(),
      _Step.check => _checkStep(online),
    };

    final form = SafeArea(
      // The change flow runs up behind its floating row.
      top: !change,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(kAuthGutter, 8, kAuthGutter, 24),
          // D-22: closing the screen never offers the key to a
          // password manager.
          child: AutofillGroup(
            onDisposeAction: AutofillContextAction.cancel,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [const TopRoom(), ...children],
            ),
          ),
        ),
      ),
    );

    return Stack(
      children: [
        PopScope(
          canPop: back == null && !_upgrading,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (back == null) {
              // Upgrade key step: leaving would skip the history sync.
              if (!_isLoading) _restoreHistory();
              return;
            }
            setState(() {
              _step = back;
              _fieldError = null;
              _cardError = null;
              if (back == _Step.entry) {
                _isStartingFresh = false;
                _recoveryKey = null;
              }
            });
          },
          child: Scaffold(
            body: change
                ? FloatingPage(title: 'Recovery key', child: form)
                : form,
          ),
        ),
        // The restore view is a second root Scaffold, so a toast shows in
        // both; without heroes off, leaving for Home asserts.
        if (_isLoading)
          HeroMode(
            enabled: false,
            child: _RestoreOverlay(
              key: ValueKey(_savingBackup),
              isRestore: (widget.mode == BackupPinMode.restore ||
                      widget.mode == BackupPinMode.unlockHistory) &&
                  !_savingBackup,
              phase: _restorePhase,
              backupOpened: _backupOpened,
              startedAt: _restoreStartedAt,
              convIndex: _convIndex,
              convTotal: _convTotal,
              msgCurrent: _msgCurrent,
              msgTotal: _msgTotal,
              chatsLeft: _chatsLeft,
              // R1 (D8): Home now; the sync carries on without the screen.
              // The router still holds needsRestore from before the key came
              // back and would send Home straight back here (device run
              // 2026-11-14), so re-check it first, as the sync's end does.
              onFinishLater: () {
                ref.invalidate(encryptionSyncProvider);
                context.go(AppRoutes.home);
              },
            ),
          ),
      ],
    );
  }

  List<Widget> _header(
    String title,
    String body, {
    IconData icon = AppIcons.key,
  }) {
    final change = widget.mode == BackupPinMode.change;
    final align = change ? TextAlign.start : TextAlign.center;
    final t = context.t;
    return [
      if (!change) ...[
        Center(
          child: Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: t.accent,
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
            ),
            child: Icon(icon, color: t.onAccent, size: 28),
          ),
        ),
        const SizedBox(height: 12),
      ],
      AuthTitle(title, align: align),
      const SizedBox(height: 8),
      Text(body, textAlign: align, style: authBodyStyle(context)),
      const SizedBox(height: 16),
    ];
  }

  Widget _textAction(String label, VoidCallback onPressed) => Center(
    child: AppButton(
      variant: AppButtonVariant.text,
      onPressed: _isLoading ? null : onPressed,
      child: Text(label),
    ),
  );

  Widget _primary(
    String label,
    VoidCallback? onPressed, {
    bool needsNetwork = false,
    bool online = true,
  }) => OfflineDim(
    online: !needsNetwork || online,
    child: AppButton(
      expanded: true,
      onPressed: _isLoading || (needsNetwork && !online) ? null : onPressed,
      child: Text(label),
    ),
  );

  List<Widget> _changeIntro() => [
    const SizedBox(height: 8),
    Text(
      'Make a new recovery key for your backup. Your old key or PIN '
      'stops working once the new one is saved.',
      style: authBodyStyle(context),
    ),
    const SizedBox(height: 16),
    _primary('Make a new key', _newKey),
  ];

  Widget _keyField({required String label, required VoidCallback onDone}) =>
      AuthTextField(
        controller: _restoreInput,
        focusNode: _restoreFocus,
        label: label,
        keyField: true,
        obscureText: _obscured,
        textCapitalization: TextCapitalization.characters,
        textInputAction: TextInputAction.done,
        errorText: _fieldError,
        suffixIcon: PasswordToggle(
          obscured: _obscured,
          noun: 'key',
          onPressed: () => setState(() => _obscured = !_obscured),
        ),
        onChanged: (_) => setState(() {
          _fieldError = null;
          _cardError = null;
        }),
        onEditingComplete: onDone,
      );

  /// Signal P3 prompt (§10): once after the update, and from the banner.
  /// Unlock mode is the same form with its own words.
  List<Widget> _promptForm(bool online) {
    final unlock = widget.mode == BackupPinMode.unlockHistory;
    final go = unlock ? _unlockHistory : _turnOnHistory;
    return [
      ..._header(
        unlock ? kUnlockHistoryTitle : kHistoryPromptTitle,
        unlock ? kUnlockHistoryBody : kHistoryPromptBody,
        icon: unlock ? AppIcons.key : AppIcons.historyBackup,
      ),
      _keyField(label: 'Recovery key', onDone: go),
      if (_cardError != null) _ErrorCard(_cardError!),
      const SizedBox(height: 16),
      _primary(
        unlock ? 'Restore' : 'Turn on',
        _restoreInput.text.trim().isEmpty ? null : go,
        needsNetwork: true,
        online: online,
      ),
      if (!online) const OfflineActionHint(),
      const SizedBox(height: 8),
      if (!widget.required) _textAction(kHistoryPromptLater, _later),
      _textAction(kNoRecoveryKeyAction, _noKey),
    ];
  }

  /// Signal P3 change mode, `v2:` accounts (§7 step 1).
  List<Widget> _currentForm(bool online) => [
    const SizedBox(height: 8),
    AuthTitle(kCurrentKeyTitle, align: TextAlign.start),
    const SizedBox(height: 8),
    Text(kCurrentKeyBody, style: authBodyStyle(context)),
    const SizedBox(height: 16),
    _keyField(label: 'Current recovery key', onDone: _checkCurrent),
    if (_cardError != null) _ErrorCard(_cardError!),
    const SizedBox(height: 16),
    _primary(
      'Continue',
      _restoreInput.text.trim().isEmpty ? null : _checkCurrent,
      needsNetwork: true,
      online: online,
    ),
    if (!online) const OfflineActionHint(),
    const SizedBox(height: 8),
    _textAction(kNoCurrentKeyAction, _noKey),
  ];

  List<Widget> _restoreForm(bool online) => [
    ..._header(
      'Restore your messages',
      'Enter the recovery key you saved. If you set a 6-digit PIN '
          'before, enter that instead.',
      icon: AppIcons.lock,
    ),
    AuthTextField(
      controller: _restoreInput,
      focusNode: _restoreFocus,
      label: 'Recovery key or PIN',
      keyField: true,
      obscureText: _obscured,
      textCapitalization: TextCapitalization.characters,
      textInputAction: TextInputAction.done,
      autofillHints: const [AutofillHints.password],
      errorText: _fieldError,
      suffixIcon: PasswordToggle(
        obscured: _obscured,
        noun: 'key',
        onPressed: () => setState(() => _obscured = !_obscured),
      ),
      onChanged: (_) => setState(() {
        _fieldError = null;
        _cardError = null;
      }),
      onEditingComplete: _restore,
    ),
    if (_cardError != null) _ErrorCard(_cardError!),
    const SizedBox(height: 16),
    _primary(
      'Restore',
      _restoreInput.text.trim().isEmpty ? null : _restore,
      needsNetwork: true,
      online: online,
    ),
    if (!online) const OfflineActionHint(),
    const SizedBox(height: 8),
    _textAction('I lost it', _lostIt),
  ];

  List<Widget> _keyStep() {
    final change = widget.mode == BackupPinMode.change;
    final title = _upgrading
        ? 'Make your backup stronger'
        : _isStartingFresh
        ? 'Start fresh: save your new recovery key'
        : change
        ? 'Your new recovery key'
        : 'Save your recovery key';
    final body = _upgrading
        ? "You're in. Your backup still uses a 6-digit PIN, which is easy to "
              'guess. Save this recovery key to replace it.'
        : _isStartingFresh
        ? "You'll need this recovery key to open your messages on a new "
              'phone.'
        : 'Your messages are locked so only you can read them. This recovery '
              'key opens them again after a reinstall or on a new phone. '
              'Nobody else has it, and nobody can make you a new copy.';
    final t = context.t;
    return [
      if (widget.isOptionalSetup && widget.mode == BackupPinMode.setup) ...[
        Text(
          'Set up a recovery key to protect your messages.',
          textAlign: TextAlign.center,
          style: authBodyStyle(
            context,
          ).copyWith(color: t.ink, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 12),
      ],
      ..._header(title, body),
      _KeyBlock(_recoveryKey!),
      const SizedBox(height: 10),
      AppButton(
        variant: AppButtonVariant.secondary,
        expanded: true,
        onPressed: _copyKey,
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.copy, size: 18),
            SizedBox(width: 8),
            Flexible(child: Text('Copy')),
          ],
        ),
      ),
      const SizedBox(height: 6),
      Text(
        "Save it in your password manager or write it down. Don't keep it "
        'only on this phone.',
        style: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft),
      ),
      const SizedBox(height: 14),
      _primary("I've saved it", _toCheck),
      // Signal P4 (§10): no skip. Switch day and sign-up need the key.
      if (_upgrading) _textAction('Not now', _restoreHistory),
    ];
  }

  List<Widget> _checkStep(bool online) => [
    ..._header(
      'Check your recovery key',
      'Type or paste the key you just saved. This makes sure you can get '
          'back in later.',
    ),
    // D3: the account the key belongs to, so a password manager saves it
    // under the right name. Never shown or focused.
    Offstage(
      child: ExcludeSemantics(
        child: ExcludeFocus(
          child: TextField(
            controller: _usernameHint,
            autofillHints: const [AutofillHints.username],
          ),
        ),
      ),
    ),
    AuthTextField(
      controller: _checkInput,
      focusNode: _checkFocus,
      label: 'Recovery key',
      keyField: true,
      textCapitalization: TextCapitalization.characters,
      textInputAction: TextInputAction.done,
      autofillHints: const [AutofillHints.newPassword],
      errorText: _fieldError,
      onChanged: _onCheckChanged,
      onEditingComplete: _save,
    ),
    if (_cardError != null) _ErrorCard(_cardError!),
    const SizedBox(height: 16),
    _primary(
      'Turn on backup',
      _matches ? _save : null,
      needsNetwork: true,
      online: online,
    ),
    if (!online) const OfflineActionHint(),
    const SizedBox(height: 8),
    _textAction(
      'Show the key again',
      () => setState(() {
        _fieldError = null;
        _cardError = null;
        _step = _Step.key;
      }),
    ),
    if (_upgrading) _textAction('Not now', _restoreHistory),
  ];
}

/// C1 / G2: the key in groups of 5 that wrap whole, read out by TalkBack
/// one character at a time.
class _KeyBlock extends StatelessWidget {
  const _KeyBlock(this.recoveryKey);
  final String recoveryKey;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final groups = recoveryKeyGroups(recoveryKey);
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: groups.map((g) => g.split('').join(', ')).join(', then '),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
          border: Border.all(color: t.line),
        ),
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 12,
          runSpacing: 2,
          children: [
            for (final g in groups)
              Text(
                g,
                softWrap: false,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: AppType.title3,
                  height: 26 / AppType.title3,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.1,
                  color: t.ink,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// E4: a save / restore failure, ink text with an error icon, announced once.
class _ErrorCard extends StatelessWidget {
  const _ErrorCard(this.message);
  final String message;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
          border: Border.all(color: t.line),
        ),
        child: appFieldError(context, message),
      ),
    );
  }
}

/// Full-screen modal shown during PIN restore. Replaces the previous
/// single-line "Processing key derivation…" string with a state-driven
/// progress display: per-step icon, friendly label, animated progress
/// dots, and an elapsed-time ticker. Hovered backdrop so the form is
/// clearly disabled.
class _RestoreOverlay extends StatefulWidget {
  const _RestoreOverlay({
    super.key,
    required this.isRestore,
    required this.phase,
    this.backupOpened = 0,
    required this.startedAt,
    required this.convIndex,
    required this.convTotal,
    required this.msgCurrent,
    required this.msgTotal,
    this.chatsLeft = 0,
    this.onFinishLater,
  });

  /// J1: restore gets the progress view; saving a backup (setup, change,
  /// upgrade, Start Fresh) gets the saving card below.
  final bool isRestore;
  final RestorePhase phase;

  /// 0–1: the first stretch of the bar.
  final double backupOpened;
  final DateTime? startedAt;
  final int convIndex;
  final int convTotal;
  final int msgCurrent;
  final int msgTotal;

  /// R1: chats not downloaded yet, while offline.
  final int chatsLeft;
  final VoidCallback? onFinishLater;

  @override
  State<_RestoreOverlay> createState() => _RestoreOverlayState();
}

/// The capybara reads while something comes in, rests while the phone is
/// offline, and celebrates at the end.
@visibleForTesting
CapyAct restoreAct(RestorePhase phase) => switch (phase) {
  RestorePhase.ready => CapyAct.celebrate,
  RestorePhase.waitingForNetwork => CapyAct.rest,
  _ => CapyAct.read,
};

/// R1: the restore card's line while offline.
@visibleForTesting
String offlineRestoreLine(int chatsLeft) =>
    "You're offline. $chatsLeft ${chatsLeft == 1 ? 'chat' : 'chats'} left. "
    "We'll carry on when you're back.";

bool _checkingKey(RestorePhase p) =>
    p == RestorePhase.idle || p == RestorePhase.deriving;

/// The capybara's size in the centre, while the key is checked, and at the top.
const double _kCapyCentre = 200;
const double _kCapyDocked = 120;

class _RestoreOverlayState extends State<_RestoreOverlay>
    with SingleTickerProviderStateMixin {
  late final Stopwatch _stopwatch;
  late final AnimationController _pulseCtrl;

  late final bool _isRestore = widget.isRestore;

  /// J6: the count line is announced at most once per 10% step.
  int _announcedStep = -1;
  String _announced = '';

  /// The key is accepted: the capybara goes up and the progress comes in.
  late bool _docked = !_checkingKey(widget.phase);

  @override
  void initState() {
    super.initState();
    _stopwatch = Stopwatch()..start();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100), // motion-allow: breathing loop, like the skeleton
    );
    if (_isRestore) return;
    // Tick the elapsed-time display every second.
    _tick();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_isRestore) return;
    // G5: reduced motion parks the saving card's pulse at full strength.
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulseCtrl.value = 1;
    } else if (!_pulseCtrl.isAnimating) {
      _pulseCtrl.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(_RestoreOverlay old) {
    super.didUpdateWidget(old);
    if (!_checkingKey(widget.phase)) _docked = true;
  }

  @override
  void dispose() {
    _stopwatch.stop();
    _ticker?.cancel();
    _pulseCtrl.dispose();
    super.dispose();
  }

  Timer? _ticker;
  void _tick() => _ticker =
      Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));

  String _formatElapsed() {
    final s = _stopwatch.elapsed.inSeconds;
    if (s < 60) return '${s}s';
    final m = s ~/ 60;
    final r = s % 60;
    return '${m}m ${r.toString().padLeft(2, '0')}s';
  }

  IconData _iconFor(RestorePhase phase) {
    switch (phase) {
      case RestorePhase.deriving:
        return AppIcons.key;
      case RestorePhase.openingBackup:
        return AppIcons.archive;
      case RestorePhase.finalisingKey:
        return AppIcons.unlocked;
      case RestorePhase.fetchingConvs:
        return AppIcons.chat;
      case RestorePhase.downloadingMsgs:
        return AppIcons.restore;
      case RestorePhase.decrypting:
        return AppIcons.key;
      case RestorePhase.waitingForNetwork:
        return AppIcons.noInternet;
      case RestorePhase.ready:
        return AppIcons.checkCircle;
      case RestorePhase.idle:
        return AppIcons.duration;
    }
  }

  /// The history backup fills the first fifth of the bar, then the chats fill
  /// the rest (S13), so it never moves back. With no backup the chats have
  /// the whole bar. Null = nothing to count yet.
  double? get _fraction {
    final start = .2 * widget.backupOpened;
    if (widget.convTotal == 0) return start > 0 ? start : null;
    final chats = (widget.convIndex / widget.convTotal).clamp(0.0, 1.0);
    return start + (1 - start) * chats;
  }

  String _countLine() {
    final n = NumberFormat.decimalPattern('en');
    return [
      if (widget.convTotal > 0)
        '${n.format(widget.convIndex)} of ${n.format(widget.convTotal)} chats',
      if (widget.msgTotal > 0)
        '${n.format(widget.msgCurrent)} of ${n.format(widget.msgTotal)} '
            'messages',
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) =>
      _isRestore ? _buildRestore(context) : _buildSaving(context);

  /// J2–J6: progress card + While you wait (theme, font, notifications).
  /// Nothing here navigates, blocks or steals focus; the restore leaves only
  /// through its own frozen go(home).
  Widget _buildRestore(BuildContext context) {
    final t = context.t;
    final ready = widget.phase == RestorePhase.ready;
    final offline = widget.phase == RestorePhase.waitingForNetwork;
    final phase = widget.phase == RestorePhase.idle
        ? RestorePhase.deriving
        : widget.phase;
    final fraction = ready ? 1.0 : _fraction;
    final count = _countLine();
    // One chat (or none yet): step on messages, else the line never moves.
    final stepFraction = widget.convTotal > 1 || widget.msgTotal == 0
        ? (fraction ?? 0)
        : widget.msgCurrent / widget.msgTotal;
    final step = (stepFraction * 10).floor();
    if (step != _announcedStep || _announced.isEmpty) {
      _announcedStep = step;
      _announced = count;
    }
    final small = TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final scaler = MediaQuery.textScalerOf(context);

    final checkStage = Text(
      phase.message,
      textAlign: TextAlign.center,
      style: small,
    );
    final progress = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: t.surface,
                  borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
                  border: Border.all(color: t.line),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Ready hides the words but keeps their room, so the
                    // switches below don't jump while the capybara celebrates.
                    Opacity(
                      opacity: ready ? 0 : 1,
                      child: Semantics(
                        liveRegion: offline,
                        child: Text(
                          offline
                              ? offlineRestoreLine(widget.chatsLeft)
                              : (ready ? RestorePhase.decrypting : phase)
                                  .message,
                          style: small,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    // J6: no total yet = "In progress". A progress bar's own
                    // semantics value must be numeric, so the parked 30%
                    // segment is excluded rather than announced as 30%.
                    Semantics(
                      label: 'Restore progress',
                      value: fraction == null ? 'In progress' : null,
                      child: ExcludeSemantics(
                        excluding: fraction == null,
                        child: ClipRRect(
                          borderRadius:
                              BorderRadius.circular(WarmPopTokens.radiusSm),
                          child: LinearProgressIndicator(
                            minHeight: 6,
                            // J6: reduced motion parks the indeterminate bar.
                            value: fraction ?? (reduceMotion ? .3 : null),
                            semanticsLabel: 'Restore progress',
                            semanticsValue: fraction == null
                                ? null
                                : '${(fraction * 100).round()}%',
                            backgroundColor: t.surface2,
                            valueColor:
                                AlwaysStoppedAnimation<Color>(t.accent),
                          ),
                        ),
                      ),
                    ),
                    if (count.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Semantics(
                        liveRegion: true,
                        label: _announced,
                        child: ExcludeSemantics(
                          child: Text(
                            count,
                            style: small.copyWith(
                                fontFeatures: const [
                                  FontFeature.tabularFigures()
                                ]),
                          ),
                        ),
                      ),
                    ],
                    if (offline && widget.onFinishLater != null) ...[
                      const SizedBox(height: 4),
                      Center(
                        child: AppButton(
                          variant: AppButtonVariant.text,
                          onPressed: widget.onFinishLater,
                          child: const Text('Finish later'),
                        ),
                      ),
                    ] else ...[
                      const SizedBox(height: 8),
                      Opacity(
                        opacity: ready ? 0 : 1,
                        child: Text(
                          'Keep the app open. This takes a minute or two.',
                          style: small,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SectionHeader('While you wait'),
              const ThemeModeGroup(),
              const SectionHeader('Font'),
              const FontChoiceGroup(),
              const SizedBox(height: 12),
              const NotificationsStatusRow(),
            ],
          );

    return Scaffold(
      backgroundColor: t.bg,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) {
            // The centre is a space above the capybara, not an Align,
            // so the card can appear while the capybara slides up.
            final centreGap = ((box.maxHeight -
                        44 -
                        (scaler.scale(22) + 16 + CapySpeech.tail) -
                        12 -
                        _kCapyCentre -
                        12 -
                        scaler.scale(18)) /
                    2)
                .clamp(0.0, double.infinity);
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: _docked ? 1 : 0),
                // I2: under reduced motion the dock is a cut.
                duration: reduceMotion
                    ? Duration.zero
                    : WarmPopTokens.motionSlow,
                curve: WarmPopTokens.curveMove,
                builder: (context, k, below) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(height: centreGap * (1 - k)),
                    Center(
                      child: Semantics(
                        header: true,
                        child: CapySpeech(
                          ready ? 'Your chats are ready' : 'Unlocking your chats',
                          leading: ready
                              ? Icon(AppIcons.checkCircleOn, size: 18, color: t.success)
                              : null,
                        ),
                      ),
                    ),
                    // The hop goes up into this room.
                    const SizedBox(height: 12),
                    Center(
                      child: Capy(
                        restoreAct(widget.phase),
                        size: _kCapyCentre + (_kCapyDocked - _kCapyCentre) * k,
                      ),
                    ),
                    const SizedBox(height: 12),
                    below!,
                  ],
                ),
                child: !_docked
                    ? checkStage
                    : reduceMotion
                        ? progress
                        : TweenAnimationBuilder<double>(
                            tween: Tween(begin: 0, end: 1),
                            duration: WarmPopTokens.motionEnter,
                            builder: (context, o, c) =>
                                Opacity(opacity: o, child: c),
                            child: progress,
                          ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildSaving(BuildContext context) {
    // Saving doesn't drive [_restorePhase]: one message, still alive.
    final phase = widget.phase == RestorePhase.idle
        ? RestorePhase.deriving
        : widget.phase;

    return Stack(
      children: [
        // Restore overlay stays a warm-dark modal in both themes so the
        // progress text keeps contrast: static tokens, never theme-flipped.
        const Opacity(
          opacity: 0.55,
          child: ModalBarrier(dismissible: false, color: WarmPopTokens.ink),
        ),
        Center(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 32),
            padding: const EdgeInsets.symmetric(
                horizontal: 24, vertical: 28),
            decoration: BoxDecoration(
              color: WarmPopTokens.ink,
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusLg),
              boxShadow: const [
                BoxShadow(
                  color: WarmPopTokens.shadowDark,
                  blurRadius: 24,
                  offset: Offset(0, 8),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Pulsing icon — gives a feeling of continuous work even
                // when the underlying progress has lulls (e.g. between
                // PB pages).
                FadeTransition(
                  opacity: Tween<double>(begin: 0.4, end: 1.0).animate(
                    CurvedAnimation(
                      parent: _pulseCtrl,
                      curve: Curves.easeInOut, // motion-allow: breathing loop, like the skeleton
                    ),
                  ),
                  child: Icon(
                    _iconFor(phase),
                    color: WarmPopTokens.accent,
                    size: 44,
                  ),
                ),
                const SizedBox(height: 18),
                // Phase message — keying on phase drives a soft swap
                // animation every time the underlying state changes.
                AnimatedSwitcher(
                  duration: WarmPopTokens.motionBase,
                  transitionBuilder: (child, anim) =>
                      FadeTransition(opacity: anim, child: child),
                  child: Text(
                    'Locking your backup…',
                    key: ValueKey(phase),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: WarmPopTokens.surface,
                      fontSize: AppType.body,
                      height: 22 / AppType.body,
                      fontWeight: FontWeight.w600,
                      decoration: TextDecoration.none,
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                LinearProgressIndicator(
                  // G5: parked like the restore bar under reduced motion.
                  value: MediaQuery.disableAnimationsOf(context) ? .3 : null,
                  minHeight: 4,
                  backgroundColor: WarmPopTokens.lineDark,
                  valueColor: const AlwaysStoppedAnimation<Color>(
                      WarmPopTokens.accent),
                ),
                const SizedBox(height: 12),
                Text(
                  'Elapsed ${_formatElapsed()}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: WarmPopTokens.inkSoftDark,
                    fontSize: AppType.footnote,
                    height: 18 / AppType.footnote,
                    decoration: TextDecoration.none,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
