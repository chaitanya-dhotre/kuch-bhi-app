import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/router/app_router.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../../domain/entities/conversation.dart';
import '../../../domain/entities/user.dart';
import '../../chat/widgets/chat_info_cards.dart';
import '../../security/key_change_providers.dart';
import '../../security/security_code_screen.dart';
import 'profile_screen.dart';

/// H5: the `/view-profile` route body. A restored route or a bad deep link
/// has no chat in `extra`; show the unavailable state instead of crashing.
Widget viewProfileFromExtra(Object? extra) => switch (extra) {
  Conversation(:final otherUser?) => ViewProfileScreen(
    user: otherUser,
    conversation: extra,
  ),
  _ => const ProfileUnavailableScreen(),
};

/// The page behind a friend's name: from their chat, and from Home's
/// "Chat info".
class ViewProfileScreen extends ConsumerWidget {
  const ViewProfileScreen({
    super.key,
    required this.user,
    required this.conversation,
  });

  final User user;
  final Conversation conversation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final pin = ref.watch(contactKeyProvider(user.id)).asData?.value;
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Profile',
        titleShown: false,
        child: SingleChildScrollView(
          // The cards' edge, as in Settings and Group info.
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
          child: Column(
            children: [
              const TopRoom(),
              ProfileHeader(user: user),
              const SizedBox(height: 32),
              ChatInfoCards(conversation: conversation),
              const SizedBox(height: 12),
              SettingsGroup(
                children: [
                  // K1: one node that reads the code digit by digit; the whole
                  // row copies, so the trailing icon is only a sign.
                  Semantics(
                    button: true,
                    label: 'Friend code ${spacedCode(user.friendCode)}',
                    hint: 'Copy friend code',
                    excludeSemantics: true,
                    child: SettingsTile(
                      icon: AppIcons.friendCode,
                      title: 'Friend code',
                      subtitle: user.friendCode,
                      onTap: () => copyFriendCode(context, user.friendCode),
                      trailing: Icon(
                        AppIcons.copy,
                        size: 18,
                        color: t.inkFaint,
                      ),
                    ),
                  ),
                  // F3 D7: the contact's security code and whether it is checked.
                  if (pin != null)
                    SettingsTile(
                      key: const ValueKey('profile-security-code'),
                      icon: AppIcons.shield,
                      title: 'Security code',
                      subtitle: pin.isPending
                          ? 'Changed, check it'
                          : (pin.verified ? 'Verified' : 'Not verified'),
                      trailing: Icon(
                        AppIcons.chevronRight,
                        size: 18,
                        color: t.inkFaint,
                      ),
                      onTap: () => openSecurityCode(
                        context,
                        userId: user.id,
                        name: user.displayName,
                        avatarUrl: user.avatarUrl,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ProfileUnavailableScreen extends StatelessWidget {
  const ProfileUnavailableScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Profile',
        child: EmptyState(
          title: 'Profile unavailable',
          action: AppButton(
            variant: AppButtonVariant.secondary,
            onPressed: () =>
                context.canPop() ? context.pop() : context.go(AppRoutes.home),
            child: const Text('Go back'),
          ),
        ),
      ),
    );
  }
}
