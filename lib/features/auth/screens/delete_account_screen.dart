import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/widgets/first_line_icon.dart';
import '../../../services/signal_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/floating.dart';
import '../../../data/local/database/app_database.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../providers/auth_provider.dart';
import '../widgets/auth_text_field.dart';
import '../widgets/auth_ui.dart';

const kAccountDeletedToast = 'Your account was deleted.';
const kDeleteOffline = "You're offline.";

/// Spec A2 body list.
const kDeleteAccountLines = [
  'Your profile, friends and requests are removed.',
  'Messages, photos and files you sent are deleted from the server.',
  'Your recovery key backup is deleted. Nobody can bring this account back.',
  'You leave every group.',
  'Friends keep copies of messages already on their phones.',
];

/// A2: the groups where [myId] is the only admin and someone else remains
/// (the server then promotes the member who joined first, spec D-3).
/// [members] = every member row of every group chat, `left` rows included.
int soleAdminGroupCount(
  String myId,
  Iterable<ConversationMembersTableData> members,
) {
  final byConv = <String, List<ConversationMembersTableData>>{};
  for (final m in members) {
    if (m.role != 'left') (byConv[m.conversationId] ??= []).add(m);
  }
  return byConv.values.where((rows) {
    final mine = rows.where((m) => m.userId == myId).firstOrNull;
    final others = rows.where((m) => m.userId != myId);
    return mine?.role == 'admin' &&
        others.isNotEmpty &&
        !others.any((m) => m.role == 'admin');
  }).length;
}

String soleAdminLine(int n) => n == 1
    ? "You're the only admin of 1 group. The member who joined first becomes admin."
    : "You're the only admin of $n groups. The member who joined first becomes admin.";

Future<int> _loadSoleAdminCount(AppDatabase db, String myId) async {
  final dao = db.conversationsDao;
  final rows = <ConversationMembersTableData>[];
  for (final mine in await dao.getMembershipsOfUser(myId)) {
    final conv = await dao.getConversationById(mine.conversationId);
    if (conv?.type != 'group') continue;
    rows.addAll(await dao.getAllMembersForConversation(mine.conversationId));
  }
  return soleAdminGroupCount(myId, rows);
}

/// Account deletion A2–A5: a full page, re-auth by password or a fresh
/// Google sign-in (D-10). Every control keeps its place in every state.
class DeleteAccountScreen extends ConsumerStatefulWidget {
  const DeleteAccountScreen({super.key, this.soleAdminCount});

  /// Tests inject the count; null loads it from the local DB.
  final Future<int> Function()? soleAdminCount;

  @override
  ConsumerState<DeleteAccountScreen> createState() =>
      _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends ConsumerState<DeleteAccountScreen> {
  final _password = TextEditingController();
  bool _obscured = true;
  bool _busy = false;
  String? _error;
  late final Future<int> _soleAdmins;

  @override
  void initState() {
    super.initState();
    _soleAdmins = widget.soleAdminCount?.call() ?? _loadFromDb();
    _password.addListener(() => setState(() {}));
  }

  Future<int> _loadFromDb() async {
    final auth = ref.read(authProvider).value;
    if (auth is! AuthAuthenticated) return 0;
    try {
      return await _loadSoleAdminCount(
          ref.read(appDatabaseProvider), auth.user.id);
    } catch (e) {
      debugPrint('[Delete] admin count failed: $e');
      return 0;
    }
  }

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _run({String? password, String? googleIdToken}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    // Signal P5 (D-14): a signed leave in each group first, so members'
    // chains show it. A wrong password below still leaves those groups.
    await ref.read(groupChainServiceProvider).leaveAll();
    final error = await ref
        .read(authProvider.notifier)
        .deleteAccount(password: password, googleIdToken: googleIdToken);
    if (error == null) {
      // The router is already leaving this page; the root context outlives it.
      final ctx = rootNavigatorKey.currentContext;
      if (ctx != null && ctx.mounted) showToast(ctx, kAccountDeletedToast);
      return;
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _error = error;
      });
    }
  }

  Future<void> _withGoogle() async {
    String? token;
    try {
      token = await ref.read(authProvider.notifier).freshGoogleIdToken();
    } catch (e) {
      debugPrint('[Delete] Google re-auth failed: $e');
      if (mounted) setState(() => _error = kDeleteFailed);
      return;
    }
    if (token == null || !mounted) return; // picker cancelled
    await _run(googleIdToken: token);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final online = ref.watch(isOnlineProvider).value ?? true;
    final canDelete = online && !_busy && _password.text.isNotEmpty;
    final body = authBodyStyle(context);
    final small =
        TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft);
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Delete account',
        child: FutureBuilder<int>(
          future: _soleAdmins,
          // Local and fast: the page draws once it is known, so the admin
          // line never pushes the field down after first paint.
          builder: (context, snap) => !snap.hasData
              ? const SizedBox.shrink()
              : ListView(
                  padding: const EdgeInsets.fromLTRB(
                      kAuthGutter, 8, kAuthGutter, 32),
                  children: [
                    const TopRoom(),
                    for (final line in kDeleteAccountLines)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('•  ', style: body),
                            Expanded(child: Text(line, style: body)),
                          ],
                        ),
                      ),
                    if (snap.data! > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          soleAdminLine(snap.data!),
                          key: const ValueKey('delete-admin-line'),
                          style: body.copyWith(
                              color: t.ink, fontWeight: FontWeight.w600),
                        ),
                      ),
                    const SizedBox(height: 24),
                    AuthTextField(
                      controller: _password,
                      label: 'Password',
                      obscureText: _obscured,
                      readOnly: _busy,
                      textInputAction: TextInputAction.done,
                      autofillHints: const [AutofillHints.password],
                      suffixIcon: PasswordToggle(
                        obscured: _obscured,
                        onPressed: () =>
                            setState(() => _obscured = !_obscured),
                      ),
                      onChanged: (_) {
                        if (_error != null) setState(() => _error = null);
                      },
                      onEditingComplete: canDelete
                          ? () => _run(password: _password.text)
                          : null,
                    ),
                    // A4: the error's fixed slot (two lines kept).
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 44),
                      child: Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: _error == null
                            ? null
                            : Semantics(
                                liveRegion: true,
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    FirstLineIcon(
                                      lineHeight: 18,
                                      child: Icon(AppIcons.error,
                                          size: 16, color: t.error),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(_error!,
                                          key: const ValueKey('delete-error'),
                                          style: small.copyWith(color: t.ink)),
                                    ),
                                  ],
                                ),
                              ),
                      ),
                    ),
                    OfflineDim(
                      online: online,
                      child: AppButton(
                        key: const ValueKey('delete-account-button'),
                        variant: AppButtonVariant.danger,
                        expanded: true,
                        busy: _busy,
                        onPressed: canDelete
                            ? () => _run(password: _password.text)
                            : null,
                        child: const Text('Delete account'),
                      ),
                    ),
                    // A2: offline swaps the Google line in the same slot.
                    SizedBox(
                      height: 48,
                      child: Center(
                        child: online
                            ? AppButton(
                                key: const ValueKey('delete-with-google'),
                                variant: AppButtonVariant.text,
                                onPressed: _busy ? null : _withGoogle,
                                child: const Text(
                                    'Signed up with Google? Confirm with Google',
                                    textAlign: TextAlign.center),
                              )
                            : Text(kDeleteOffline,
                                key: const ValueKey('delete-offline'),
                                style: small),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
