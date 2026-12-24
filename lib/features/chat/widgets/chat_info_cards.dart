import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/page_motion.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../../domain/entities/conversation.dart';
import '../../groups/providers/group_admin_provider.dart'
    show disappearingDurationProvider;
import '../../media/screens/media_docs_screen.dart';
import '../../starred_messages/screens/starred_messages_screen.dart';
import '../show_in_chat.dart';
import 'disappearing_dialog.dart';
import 'mute_sheet.dart';

/// The first two cards of the page behind a chat's name, the same for a
/// friend (their profile) and a group (Group info): what is in the chat, and
/// how it behaves (floating layout, part 1).
class ChatInfoCards extends ConsumerWidget {
  const ChatInfoCards({
    super.key,
    required this.conversation,
    this.isLeft = false,
    this.online = true,
  });

  final Conversation conversation;

  /// Someone who left the group can still look things up, nothing more.
  final bool isLeft;

  /// Group info greys what needs the server and says so once for the page.
  final bool online;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = conversation.id;
    final chevron = Icon(
      AppIcons.chevronRight,
      size: 18,
      color: context.t.inkFaint,
    );
    void open(Widget page) => unawaited(
      Navigator.of(context).push(KbPageRoute<void>(builder: (_) => page)),
    );

    final look = SettingsGroup(
      children: [
        SettingsTile(
          icon: AppIcons.search,
          title: 'Search in this chat',
          trailing: chevron,
          onTap: () => showInChat(context, ref, conversation),
        ),
        SettingsTile(
          icon: AppIcons.photos,
          title: 'Media and docs',
          trailing: chevron,
          onTap: () => open(MediaDocsScreen(conversationId: id)),
        ),
        SettingsTile(
          icon: AppIcons.star,
          title: 'Starred messages',
          trailing: chevron,
          onTap: () => open(StarredMessagesScreen(conversationId: id)),
        ),
      ],
    );
    if (isLeft) return look;

    final now = DateTime.now();
    final muteUntil = ref.watch(muteUntilProvider(id)).valueOrNull;
    final muted = muteUntil != null && muteUntil.isAfter(now);
    final duration = ref.watch(disappearingDurationProvider(id)).valueOrNull;
    return Column(
      children: [
        look,
        const SizedBox(height: 12),
        // The value is a second line: beside the title it runs into it at
        // large text sizes.
        SettingsGroup(
          children: [
            // Mute spec S4: local, so never greyed offline.
            SettingsTile(
              icon: muted ? AppIcons.muteOn : AppIcons.mute,
              title: 'Mute notifications',
              subtitle: muteLabel(muteUntil, now),
              trailing: chevron,
              onTap: () => onMuteTap(context, ref, id, muteUntil),
            ),
            Opacity(
              opacity: online ? 1 : .38,
              child: IgnorePointer(
                ignoring: !online,
                child: SettingsTile(
                  icon: AppIcons.disappearing,
                  title: 'Disappearing messages',
                  subtitle: disappearingDurationLabel(duration ?? 0),
                  trailing: chevron,
                  onTap: online
                      ? () =>
                            unawaited(showDisappearingDialog(context, ref, id))
                      : null,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
