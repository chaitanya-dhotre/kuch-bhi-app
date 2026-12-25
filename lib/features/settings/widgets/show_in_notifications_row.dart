import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/check_disc.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../../data/local/database/app_database.dart';
import '../../../services/fcm_service.dart';
import '../../../services/notification_detail.dart';
import '../../app_lock/app_lock_controller.dart';

/// The choice in Settings; what one chat really shows is
/// [notificationDetail]'s to say.
final showInNotificationsProvider = StreamProvider<NotificationDetail>(
  (ref) => ref
      .watch(appDatabaseProvider)
      .settingsDao
      .watchSetting(kShowInNotifications)
      .map(chosenDetail),
);

extension on NotificationDetail {
  String get label => switch (this) {
    NotificationDetail.message => 'Name and message',
    NotificationDetail.kind => 'Name and kind',
    NotificationDetail.nothing => 'No name or message',
  };

  String get about => switch (this) {
    NotificationDetail.message =>
      'Who wrote and the text. In chats with disappearing messages, only the '
          'kind.',
    NotificationDetail.kind =>
      'Who wrote and, for example, "New message" or "Photo"',
    NotificationDetail.nothing => 'Only "New message"',
  };

  IconData get icon => switch (this) {
    NotificationDetail.message => AppIcons.chat,
    NotificationDetail.kind => AppIcons.bell,
    NotificationDetail.nothing => AppIcons.hide,
  };
}

/// Notifications: what they show of a message
/// (docs/design/pages/notification-text.md §5).
class ShowInNotificationsRow extends ConsumerWidget {
  const ShowInNotificationsRow({super.key});

  Future<void> _choose(
      BuildContext context, WidgetRef ref, NotificationDetail v) async {
    try {
      await ref
          .read(appDatabaseProvider)
          .settingsDao
          .setSetting(kShowInNotifications, v.name);
      await FcmService.redrawNotifications();
    } catch (e) {
      debugPrint('[Settings] notification setting write failed: $e');
      if (context.mounted) {
        showToast(context, "Couldn't change it. Try again.", error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final now = ref.watch(showInNotificationsProvider).valueOrNull;
    // App lock's own switch wins, so it is changed there.
    final hidden = ref.watch(
        appLockProvider.select((lock) => lock.config?.hideNames ?? false));
    return SettingsTile(
      icon: AppIcons.show,
      title: 'Show in notifications',
      subtitle: hidden
          ? 'App lock hides names, so they only say "New message".'
          : now?.label,
      trailing: Icon(AppIcons.chevronRight, size: 18, color: t.inkFaint),
      onTap: hidden
          ? () => context.push(AppRoutes.appLock)
          : () => unawaited(
                showAppSheet<void>(
                  context: context,
                  builder: (sheet) => AppSheetChrome(
                    title: 'Show in notifications',
                    children: [
                      for (final v in NotificationDetail.values)
                        Semantics(
                          selected: v == now,
                          inMutuallyExclusiveGroup: true,
                          child: SettingsTile(
                            icon: v.icon,
                            title: v.label,
                            subtitle: v.about,
                            trailing: CheckDisc(selected: v == now),
                            onTap: () {
                              Navigator.of(sheet).pop();
                              unawaited(_choose(context, ref, v));
                            },
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                        child: Text(
                          'With "Name and message", other apps and watches '
                          'that can read your notifications see the text too.',
                          style: TextStyle(
                            fontSize: AppType.footnote,
                            height: 18 / AppType.footnote,
                            color: t.inkSoft,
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
