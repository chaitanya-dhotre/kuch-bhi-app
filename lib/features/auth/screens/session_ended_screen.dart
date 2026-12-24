import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_button.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../providers/auth_provider.dart';
import '../widgets/auth_text_field.dart';
import '../widgets/auth_ui.dart';
import '../widgets/google_sign_in_button.dart';
import '../widgets/sign_out_sheet.dart';

const kSessionEndedBody = 'Your sign-in on this phone has ended. Sign in to '
    'keep chatting. Your chats, and any messages waiting to send, stay on '
    'this phone.';
const kVerificationSentCopy = 'Sent. Open the link in the email, then sign in.';

enum _Busy { none, password, google, resend }

/// Session-ended S1–S4: sign the same account back in; nothing was wiped.
/// The error slot always holds two lines, so no control moves when it fills.
class SessionEndedScreen extends ConsumerStatefulWidget {
  const SessionEndedScreen({super.key});

  @override
  ConsumerState<SessionEndedScreen> createState() => _SessionEndedState();
}

class _SessionEndedState extends ConsumerState<SessionEndedScreen> {
  final _password = TextEditingController();
  bool _obscure = true;
  bool _usePassword = false; // S2: Google accounts start on the Google button
  bool _notConfirmed = false;
  String? _error;
  _Busy _busy = _Busy.none;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  bool get _online => ref.read(isOnlineProvider).valueOrNull ?? true;

  Future<void> _signIn({required bool google}) async {
    if (_busy != _Busy.none || !_online) return;
    if (!google && _password.text.isEmpty) {
      setState(() => _error = 'Enter your password');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _busy = google ? _Busy.google : _Busy.password);
    final error = await ref
        .read(authProvider.notifier)
        .signInAgain(password: google ? null : _password.text);
    if (!mounted) return;
    if (error == null && !google) TextInput.finishAutofillContext();
    setState(() {
      _busy = _Busy.none;
      _error = error;
      _notConfirmed = error == kNotConfirmedCopy;
    });
  }

  Future<void> _resend(String email) async {
    if (_busy != _Busy.none || !_online) return;
    setState(() => _busy = _Busy.resend);
    final error =
        await ref.read(authProvider.notifier).requestVerification(email);
    if (!mounted) return;
    setState(() {
      _busy = _Busy.none;
      _error = error ?? kVerificationSentCopy;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final auth = ref.watch(authProvider).valueOrNull;
    // Signed back in or out: the router is already leaving this screen.
    if (auth is! AuthSessionEnded) return Scaffold(backgroundColor: t.bg);
    final user = auth.user;
    final google = ref.watch(signInMethodProvider).valueOrNull == 'google';
    final passwordFirst = !google || _usePassword;
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final idle = _busy == _Busy.none;

    final passwordField = AuthTextField(
      controller: _password,
      label: 'Password',
      obscureText: _obscure,
      textInputAction: TextInputAction.done,
      autofillHints: const [AutofillHints.password],
      onEditingComplete: () => _signIn(google: false),
      suffixIcon: PasswordToggle(
        obscured: _obscure,
        onPressed: () => setState(() => _obscure = !_obscure),
      ),
    );
    final errorSlot = SizedBox(
      key: const ValueKey('session-ended-error'),
      height: 44, // two lines of 13/18 + 8: reserved (controls stay put)
      child: Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Semantics(
          liveRegion: true,
          child: Text(
            _error ?? '',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                fontSize: AppType.footnote,
                height: 18 / AppType.footnote,
                color: _error == kVerificationSentCopy ? t.inkSoft : t.error),
          ),
        ),
      ),
    );
    final primary = OfflineDim(
      online: online,
      child: passwordFirst
          ? AppButton(
              expanded: true,
              busy: _busy == _Busy.password,
              onPressed: online && idle ? () => _signIn(google: false) : null,
              child: const Text('Sign in'),
            )
          : GoogleSignInButton(
              busy: _busy == _Busy.google,
              onPressed: online && idle ? () => _signIn(google: true) : null,
            ),
    );
    final email = user.email;
    final Widget link;
    if (_notConfirmed && email.isNotEmpty) {
      link = AppButton(
        variant: AppButtonVariant.text,
        busy: _busy == _Busy.resend,
        onPressed: online && idle ? () => _resend(email) : null,
        child: const Text('Send the link again'),
      );
    } else if (google) {
      link = AppButton(
        variant: AppButtonVariant.text,
        onPressed: idle
            ? () => setState(() {
                  _usePassword = !_usePassword;
                  _error = null;
                })
            : null,
        child: Text(
            _usePassword ? 'Use Google instead' : 'Use password instead'),
      );
    } else {
      link = AppButton(
        variant: AppButtonVariant.text,
        onPressed: idle ? () => context.push(AppRoutes.forgotPassword) : null,
        child: const Text('Forgot password?'),
      );
    }

    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: t.bg,
        body: SafeArea(
          child: CustomScrollView(
            slivers: [
              SliverFillRemaining(
                hasScrollBody: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: kAuthGutter),
                  child: AutofillGroup(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const SizedBox(height: 48),
                        const AuthTitle('Sign in again', align: TextAlign.start),
                        const SizedBox(height: 8),
                        Text(kSessionEndedBody, style: authBodyStyle(context)),
                        const SizedBox(height: 24),
                        _IdentityRow(
                          name: user.displayName,
                          username: user.username,
                          avatarUrl: user.avatarUrl,
                        ),
                        const SizedBox(height: 16),
                        if (passwordFirst) ...[
                          passwordField,
                          errorSlot,
                          primary,
                        ] else ...[
                          primary,
                          errorSlot,
                        ],
                        if (!online) const OfflineActionHint(),
                        const SizedBox(height: 4),
                        Center(child: link),
                        const Spacer(),
                        const SizedBox(height: 24),
                        Center(
                          child: AppButton(
                            variant: AppButtonVariant.text,
                            onPressed: idle
                                ? () => confirmSignOut(context, ref)
                                : null,
                            child: const Text('Sign out of this phone'),
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// D-8: the account is locked to the cached user; no account field.
class _IdentityRow extends StatelessWidget {
  const _IdentityRow({
    required this.name,
    required this.username,
    this.avatarUrl,
  });
  final String name;
  final String username;
  final String? avatarUrl;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Semantics(
      label: 'Signing in as $name, @$username',
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: t.surface,
          border: Border.all(color: t.line),
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        ),
        child: Row(children: [
          AppAvatar(url: avatarUrl, initials: initialsOf(name)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: AppType.body,
                        height: 22 / AppType.body,
                        fontWeight: FontWeight.w600,
                        color: t.ink)),
                Text('@$username',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: AppType.subheadline, height: 20 / AppType.subheadline, color: t.inkSoft)),
              ],
            ),
          ),
        ]),
      ),
    );
  }
}
