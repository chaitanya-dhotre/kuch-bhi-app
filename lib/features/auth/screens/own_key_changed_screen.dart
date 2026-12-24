import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_dialog.dart';
import '../../../core/widgets/app_toast.dart';
import '../../security/own_key_actions.dart';

/// Key-change-warning spec E1: the server holds a different key for me than
/// this phone does. Never acted on silently; the user keeps this phone's
/// key (re-published) or removes it and restores with the recovery key.
class OwnKeyChangedScreen extends ConsumerStatefulWidget {
  const OwnKeyChangedScreen({super.key});

  @override
  ConsumerState<OwnKeyChangedScreen> createState() =>
      _OwnKeyChangedScreenState();
}

class _OwnKeyChangedScreenState extends ConsumerState<OwnKeyChangedScreen> {
  var _busy = false;

  Future<void> _keep() async {
    setState(() => _busy = true);
    try {
      await keepOwnKey(ref);
    } catch (_) {
      if (mounted) {
        showToast(
          context,
          "Couldn't reach the server. Check your connection and try again.",
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restore() async {
    final ok = await showConfirmDialog(
      context: context,
      title: 'Restore on this phone?',
      body:
          'Messages here stay locked until you type your new recovery key.',
      confirmLabel: 'Continue',
    );
    if (!ok || !mounted) return;
    await dropOwnKeyForRestore(ref);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: t.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: t.surface2,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      AppIcons.shield,
                      size: 32,
                      color: t.accentText,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Semantics(
                  header: true,
                  child: Text(
                    'Your security code changed',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: AppType.title1,
                      height: 34 / AppType.title1,
                      fontWeight: FontWeight.w700,
                      color: t.ink,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Your account was set up again, but not on this phone. If '
                  'that was you, restore here with your new recovery key. If '
                  "it wasn't, keep this phone's code and change your "
                  'password. Your friends will see the code change back.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: AppType.subheadline,
                    height: 22 / AppType.subheadline,
                    color: t.inkSoft,
                  ),
                ),
                const SizedBox(height: 20),
                AppButton(
                  key: const ValueKey('own-key-keep'),
                  expanded: true,
                  busy: _busy,
                  onPressed: _keep,
                  child: const Text("Keep this phone's code"),
                ),
                const SizedBox(height: 8),
                AppButton(
                  key: const ValueKey('own-key-restore'),
                  variant: AppButtonVariant.secondary,
                  expanded: true,
                  onPressed: _busy ? null : _restore,
                  child: const Text('Restore with recovery key'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
