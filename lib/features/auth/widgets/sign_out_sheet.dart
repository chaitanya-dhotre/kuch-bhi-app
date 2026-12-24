import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/busy_spinner.dart';
import '../../../data/local/database/app_database.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../../services/history_backup_service.dart';
import '../providers/auth_provider.dart';

/// What a sign-out would cost this phone right now.
class SignOutFacts {
  const SignOutFacts({
    this.backedUp = true,
    this.unsaved = false,
    this.unsent = 0,
  });

  /// The history backup is on, with its recovery key.
  final bool backedUp;

  /// Some message keys are only on this phone so far.
  final bool unsaved;

  /// Messages still waiting to be sent, or that failed.
  final int unsent;
}

final signOutFactsProvider = Provider<Future<SignOutFacts> Function()>(
  (ref) => () async {
    final backup = ref.read(historyBackupServiceProvider);
    final unsent = await ref
        .read(appDatabaseProvider)
        .messagesDao
        .getPendingMessages();
    return SignOutFacts(
      backedUp: await backup.savesKeys(),
      unsaved: await backup.hasUnsavedMessages(),
      unsent: unsent
          .where((m) => !m.isDeletedForMe && !m.isDeletedForEveryone)
          .length,
    );
  },
);

bool _opening = false;

/// The one sign-out confirm (Profile, and Sign in again's "Sign out of this
/// phone"): a bottom sheet (round 2 D7, after Atoms).
Future<void> confirmSignOut(BuildContext context, WidgetRef ref) async {
  if (_opening) return;
  _opening = true;
  var facts = const SignOutFacts();
  try {
    facts = await ref.read(signOutFactsProvider)();
  } catch (e) {
    // The sign-out itself checks the backup again.
    debugPrint('[Auth] sign-out facts failed: ${e.runtimeType}');
  } finally {
    _opening = false;
  }
  if (!context.mounted) return;
  await showAppSheet<void>(
    context: context,
    builder: (_) => SignOutSheet(facts: facts),
  );
}

enum _Phase { ask, working, unsaved }

class SignOutSheet extends ConsumerStatefulWidget {
  const SignOutSheet({super.key, required this.facts});
  final SignOutFacts facts;

  @override
  ConsumerState<SignOutSheet> createState() => _SignOutSheetState();
}

class _SignOutSheetState extends ConsumerState<SignOutSheet> {
  _Phase _phase = _Phase.ask;

  /// Asked again after a failed backup: the title and text stay while the
  /// second sign-out runs.
  bool _askedAgain = false;
  late final bool _ended;

  @override
  void initState() {
    super.initState();
    _ended = ref.read(authProvider).valueOrNull is AuthSessionEnded;
  }

  bool get _working => _phase == _Phase.working;

  /// The sheet already says these messages will be lost, so no upload is
  /// waited for.
  bool _warned(bool online) => widget.facts.unsaved && (_ended || !online);

  Future<void> _go() async {
    if (_working) return;
    final online = ref.read(isOnlineProvider).valueOrNull ?? true;
    final force = _askedAgain || _ended || _warned(online);
    setState(() => _phase = _Phase.working);
    final bool done;
    try {
      done = await ref.read(authProvider.notifier).signOut(force: force);
    } catch (e) {
      debugPrint('[Auth] sign-out failed: $e');
      if (!mounted) return;
      // The page's toast shows under the sheet, so the sheet goes.
      showToast(context, kSignOutFailed, error: true);
      Navigator.of(context).pop();
      return;
    }
    if (!mounted) return;
    if (!done) {
      setState(() {
        _phase = _Phase.unsaved;
        _askedAgain = true;
      });
      return;
    }
    final route = ModalRoute.of(context);
    if (route?.isCurrent ?? false) Navigator.of(context).pop();
  }

  List<String> _lines(bool online) {
    if (_askedAgain) return const [kSignOutUnsavedBody];
    final f = widget.facts;
    return [
      if (f.backedUp)
        kSignOutBody
      else if (_ended) // the switch is behind the sign-in
        kSignOutNoBackup
      else
        '$kSignOutNoBackup $kSignOutTurnOnFirst',
      if (_warned(online)) _ended ? kSignOutEnded : kSignOutOffline,
      if (f.unsent > 0) signOutUnsent(f.unsent),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final lines = _lines(online);
    final sheet = AppSheetChrome(
      children: [
        const SizedBox(height: 8),
        Center(
          child: Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: t.surface2,
              shape: BoxShape.circle,
            ),
            child: Icon(AppIcons.signOut, size: 26, color: t.ink),
          ),
        ),
        const SizedBox(height: 16),
        Semantics(
          header: true,
          child: Text(
            _askedAgain ? kSignOutUnsavedTitle : kSignOutTitle,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppType.title3,
              height: 26 / AppType.title3,
              fontWeight: FontWeight.w700,
              color: t.ink,
            ),
          ),
        ),
        // The first line is the plain fact; what would be lost stands out.
        for (final (i, line) in lines.indexed) ...[
          SizedBox(height: i == 0 ? 8 : 12),
          Text(
            line,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: AppType.subheadline,
              height: 22 / AppType.subheadline,
              fontWeight: i == 0 ? FontWeight.w400 : FontWeight.w600,
              color: i == 0 ? t.inkSoft : t.ink,
            ),
          ),
        ],
        const SizedBox(height: 24),
        AppButton(
          key: const Key('sign-out-go'),
          expanded: true,
          onPressed: _go,
          child: _working
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    BusySpinner(color: t.onAccent),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Semantics(
                        liveRegion: true,
                        child: const Text(kSigningOut),
                      ),
                    ),
                  ],
                )
              : Text(_askedAgain ? 'Sign out anyway' : 'Sign out'),
        ),
        const SizedBox(height: 8),
        AppButton(
          key: const Key('sign-out-cancel'),
          variant: AppButtonVariant.secondary,
          expanded: true,
          onPressed: _working ? null : () => Navigator.of(context).pop(),
          child: Text(_askedAgain ? 'Stay signed in' : 'Cancel'),
        ),
      ],
    );
    return PopScope(
      canPop: !_working,
      child: GestureDetector(
        // PopScope doesn't stop the sheet's own drag-to-close; this takes the
        // drag first while it works.
        onVerticalDragUpdate: _working ? (_) {} : null,
        child: sheet,
      ),
    );
  }
}
