import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/email_key.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/first_line_icon.dart';
import '../../../core/widgets/floating.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../auth/providers/auth_provider.dart';
import '../../auth/widgets/auth_text_field.dart';
import '../../auth/widgets/auth_ui.dart';

/// Email spec A4: ask for a confirm link to a new address. The address only
/// changes once the link is opened (with the password) on the web page.
class ChangeEmailScreen extends ConsumerStatefulWidget {
  const ChangeEmailScreen({super.key});

  @override
  ConsumerState<ChangeEmailScreen> createState() => _ChangeEmailScreenState();
}

class _ChangeEmailScreenState extends ConsumerState<ChangeEmailScreen> {
  final _field = TextEditingController();
  bool _busy = false;
  String? _error;
  String? _sentTo;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  String get _current {
    final auth = ref.read(authProvider).valueOrNull;
    return auth is AuthAuthenticated ? auth.user.email : '';
  }

  Future<void> _send() async {
    if (_busy || !(ref.read(isOnlineProvider).valueOrNull ?? true)) return;
    final next = _field.text.trim();
    final String? local = !next.contains('@')
        ? kInvalidEmailCopy
        : emailKey(next) == emailKey(_current)
            ? kSameEmailCopy
            : null;
    if (local != null) return setState(() => _error = local);
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    final error =
        await ref.read(authProvider.notifier).requestEmailChange(next);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = error;
      if (error == null) _sentTo = next;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final body = authBodyStyle(context);
    final bold = TextStyle(color: t.ink, fontWeight: FontWeight.w600);
    final small = TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft);
    final slot = !online ? kEmailOfflineCopy : _error;

    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Change email',
        child: SafeArea(
          top: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(kAuthGutter, 8, kAuthGutter, 32),
            children: _sentTo != null
                ? [
                    const TopRoom(),
                    Text.rich(
                      TextSpan(children: [
                        const TextSpan(text: 'Check '),
                        TextSpan(text: _sentTo, style: bold),
                        const TextSpan(
                            text: '. Open the link and enter your password to '
                                "finish. You'll need to sign in again after."),
                      ]),
                      key: const ValueKey('change-email-sent'),
                      style: body,
                    ),
                    const SizedBox(height: 24),
                    AppButton(
                      expanded: true,
                      onPressed: () => context.pop(),
                      child: const Text('Done'),
                    ),
                  ]
                : [
                    const TopRoom(),
                    Text.rich(
                      TextSpan(children: [
                        const TextSpan(
                            text: "We'll send a link to the new address. Your "
                                'email stays '),
                        TextSpan(text: _current, style: bold),
                        const TextSpan(text: ' until you open it.'),
                      ]),
                      style: body,
                    ),
                    const SizedBox(height: 24),
                    AuthTextField(
                      controller: _field,
                      label: 'New email',
                      keyboardType: TextInputType.emailAddress,
                      textInputAction: TextInputAction.done,
                      autofillHints: const [AutofillHints.email],
                      readOnly: _busy,
                      onChanged: (_) {
                        if (_error != null) setState(() => _error = null);
                      },
                      onEditingComplete: _send,
                    ),
                    // A4: the error's fixed slot (two lines kept).
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 44),
                      child: Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: slot == null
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
                                      child: Text(slot,
                                          key: const ValueKey(
                                              'change-email-error'),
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
                        key: const ValueKey('change-email-send'),
                        expanded: true,
                        busy: _busy,
                        onPressed: online && !_busy ? _send : null,
                        child: const Text('Send link'),
                      ),
                    ),
                  ],
          ),
        ),
      ),
    );
  }
}
