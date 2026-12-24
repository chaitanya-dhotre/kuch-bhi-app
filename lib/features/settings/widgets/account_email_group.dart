import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../auth/providers/auth_provider.dart';

const kFromGoogleCopy = 'From your Google account';

/// Email spec A3: Settings → Account. One static row, so nothing below it
/// moves. Change email only for password sign-ins (D-14): a Google
/// account's password is unknown, and the confirm page needs it.
class AccountEmailGroup extends ConsumerWidget {
  const AccountEmailGroup({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final auth = ref.watch(authProvider).valueOrNull;
    final email = auth is AuthAuthenticated ? auth.user.email : '';
    final method = ref.watch(signInMethodProvider).valueOrNull;
    final canChange = method == 'password';
    return SettingsGroup(children: [
      SettingsTile(
        key: const ValueKey('settings-email-row'),
        icon: AppIcons.mail,
        title: 'Email',
        subtitleWidget: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            MiddleEllipsisEmail(email),
            if (method == 'google') const Text(kFromGoogleCopy),
          ],
        ),
        trailing:
            canChange ? Icon(AppIcons.chevronRight, size: 18, color: t.inkFaint) : null,
        onTap: canChange ? () => context.push(AppRoutes.changeEmail) : null,
      ),
    ]);
  }
}

/// One line; a long address loses the end of its name part, never the
/// domain.
class MiddleEllipsisEmail extends StatelessWidget {
  const MiddleEllipsisEmail(this.email, {super.key});
  final String email;

  @override
  Widget build(BuildContext context) {
    final at = email.lastIndexOf('@');
    if (at < 0) {
      return Text(email, maxLines: 1, overflow: TextOverflow.ellipsis);
    }
    return Semantics(
      label: email,
      excludeSemantics: true,
      child: Row(children: [
        Flexible(
          child: Text(email.substring(0, at),
              maxLines: 1, overflow: TextOverflow.ellipsis, softWrap: false),
        ),
        Flexible(
          flex: 0,
          child: Text(email.substring(at),
              maxLines: 1, overflow: TextOverflow.ellipsis, softWrap: false),
        ),
      ]),
    );
  }
}
