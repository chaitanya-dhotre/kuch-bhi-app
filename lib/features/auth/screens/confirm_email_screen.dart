import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/floating.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../providers/auth_provider.dart';
import '../widgets/auth_ui.dart';

/// Router extra for A1: held in memory only (never stored).
class ConfirmEmailArgs {
  const ConfirmEmailArgs({required this.identity, required this.password});

  /// The email from Register, or what was typed on Login (may be a username).
  final String identity;
  final String password;

  bool get hasEmail => identity.contains('@');
}

const kResendCooldown = Duration(seconds: 60);

/// "0:42"
String resendCountdown(int seconds) =>
    'Sent. You can send again in ${seconds ~/ 60}:'
    '${(seconds % 60).toString().padLeft(2, '0')}.';

const kResendNeedsEmail = 'Sign in with your email to get a new link.';

/// Email spec A1: Confirm your email. Every control keeps its place; only
/// the message slot's text changes.
class ConfirmEmailScreen extends ConsumerStatefulWidget {
  const ConfirmEmailScreen({super.key, required this.args});
  final ConfirmEmailArgs args;

  @override
  ConsumerState<ConfirmEmailScreen> createState() => _ConfirmEmailScreenState();
}

class _ConfirmEmailScreenState extends ConsumerState<ConfirmEmailScreen> {
  late final AppLifecycleListener _lifecycle;
  bool _busy = false;
  bool _sending = false;
  String? _message;
  int _cooldown = 0;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    // Back from the mail app: try again without a tap.
    _lifecycle = AppLifecycleListener(onResume: () => _confirm(quiet: true));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _timer?.cancel();
    super.dispose();
  }

  bool get _online => ref.read(isOnlineProvider).valueOrNull ?? true;

  Future<void> _confirm({bool quiet = false}) async {
    if (_busy || !_online) return;
    setState(() => _busy = true);
    final error = await ref
        .read(authProvider.notifier)
        .confirmEmailSignIn(widget.args.identity, widget.args.password);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (error != null && !quiet) _message = error;
    });
    // Signed in: the router moves on (splash, keys, onboarding).
    if (error == null) context.go(AppRoutes.splash);
  }

  Future<void> _resend() async {
    if (_sending || _cooldown > 0 || !_online) return;
    if (!widget.args.hasEmail) {
      setState(() => _message = kResendNeedsEmail);
      return;
    }
    setState(() => _sending = true);
    final error = await ref
        .read(authProvider.notifier)
        .requestVerification(widget.args.identity);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _message = error;
      if (error == null) _startCooldown();
    });
  }

  void _startCooldown() {
    _cooldown = kResendCooldown.inSeconds;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return timer.cancel();
      setState(() {
        _cooldown--;
        if (_cooldown <= 0) timer.cancel();
      });
    });
  }

  void _back() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.login);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final body = authBodyStyle(context);
    final small = TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft);
    final slot = !online
        ? kEmailOfflineCopy
        : _message ?? (_cooldown > 0 ? resendCountdown(_cooldown) : null);

    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Confirm your email',
        child: SafeArea(
          top: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(kAuthGutter, 8, kAuthGutter, 32),
            children: [
              const TopRoom(),
              Text.rich(
                widget.args.hasEmail
                    ? TextSpan(children: [
                        const TextSpan(text: 'We sent a link to '),
                        TextSpan(
                            text: widget.args.identity,
                            style: TextStyle(
                                color: t.ink, fontWeight: FontWeight.w600)),
                        const TextSpan(text: '. Open it, then come back here.'),
                      ])
                    : const TextSpan(
                        text: 'Open the link we sent to your email, then come '
                            'back here.'),
                style: body,
              ),
              const SizedBox(height: 8),
              Text("Can't find it? Look in Spam or Promotions.", style: small),
              const SizedBox(height: 24),
              OfflineDim(
                online: online,
                child: AppButton(
                  key: const ValueKey('confirm-email-done'),
                  expanded: true,
                  busy: _busy,
                  onPressed: online && !_busy ? _confirm : null,
                  child: const Text("I've confirmed it"),
                ),
              ),
              // A1: the fixed message slot (two lines kept).
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: slot == null
                      ? null
                      : Semantics(
                          liveRegion: true,
                          child: Text(slot,
                              key: const ValueKey('confirm-email-slot'),
                              textAlign: TextAlign.center,
                              style: small),
                        ),
                ),
              ),
              AppButton(
                key: const ValueKey('confirm-email-resend'),
                variant: AppButtonVariant.text,
                busy: _sending,
                onPressed: online && !_sending && _cooldown == 0 ? _resend : null,
                child: const Text('Send the link again'),
              ),
              const SizedBox(height: 8),
              AppButton(
                key: const ValueKey('confirm-email-different'),
                variant: AppButtonVariant.text,
                onPressed: _busy ? null : _back,
                child: const Text('Use a different email'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
