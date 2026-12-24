import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/check_disc.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../chat/providers/chat_look_provider.dart';

// The two app-wide settings of docs/design/pages/chat-capybara.md.

Future<void> _save(BuildContext context, Future<void> Function() write) async {
  try {
    await write();
  } catch (e) {
    debugPrint('[Settings] chat setting write failed: $e');
    if (context.mounted) {
      showToast(context, "Couldn't change it. Try again.", error: true);
    }
  }
}

extension on CapyInChats {
  String get label => switch (this) {
    CapyInChats.moves => 'Moves',
    CapyInChats.still => 'Still',
    CapyInChats.off => 'Off',
  };

  String get about => switch (this) {
    CapyInChats.moves => 'It changes its face and hops when all is sent',
    CapyInChats.still => 'Its face changes without moving',
    CapyInChats.off => 'A plain button with the same menu',
  };
}

/// Appearance: what the capybara at the top of a chat does.
class CapyInChatsRow extends ConsumerWidget {
  const CapyInChatsRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final now =
        ref.watch(capyInChatsProvider).valueOrNull ?? CapyInChats.moves;
    return SettingsTile(
      icon: AppIcons.emoji,
      title: 'Capybara in chats',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            now.label,
            style: TextStyle(
              fontSize: AppType.footnote,
              height: 18 / AppType.footnote,
              color: t.inkSoft,
            ),
          ),
          const SizedBox(width: 8),
          Icon(AppIcons.chevronRight, size: 18, color: t.inkFaint),
        ],
      ),
      onTap: () => unawaited(
        showAppSheet<void>(
          context: context,
          builder: (sheet) => AppSheetChrome(
            title: 'Capybara in chats',
            children: [
              for (final v in CapyInChats.values)
                Semantics(
                  selected: v == now,
                  inMutuallyExclusiveGroup: true,
                  child: SettingsTile(
                    icon: switch (v) {
                      CapyInChats.moves => AppIcons.play,
                      CapyInChats.still => AppIcons.pause,
                      CapyInChats.off => AppIcons.more,
                    },
                    title: v.label,
                    subtitle: v.about,
                    trailing: CheckDisc(selected: v == now),
                    onTap: () {
                      Navigator.of(sheet).pop();
                      _save(
                        context,
                        () => ref.read(chatLookControllerProvider).setCapy(v),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Privacy: typing is shown both ways or not at all.
class ShowTypingRow extends ConsumerWidget {
  const ShowTypingRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(showTypingProvider).valueOrNull ?? true;
    void set(bool on) => _save(
      context,
      () => ref.read(chatLookControllerProvider).setShowTyping(on),
    );
    return SettingsTile(
      icon: AppIcons.keyboard,
      title: "Show when I'm typing",
      subtitle: "Off: you won't see when others type either.",
      trailing: Switch(value: on, onChanged: set),
      onTap: () => set(!on),
    );
  }
}
