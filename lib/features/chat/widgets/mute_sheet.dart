import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/widgets/app_toast.dart';
import '../../../data/local/database/app_database.dart';
import '../../../services/fcm_service.dart';
import '../../home/providers/conversations_provider.dart';
import 'message_context_menu.dart';

/// Mute spec D-3: "Always" is stored as this far-future time.
final DateTime kMuteAlways = DateTime.utc(9999);

/// Live `mute_until` of one chat, straight from the Drift row (Group info
/// row and the chat menu's trailing value).
final muteUntilProvider = StreamProvider.autoDispose.family<DateTime?, String>(
  (ref, conversationId) => ref
      .watch(appDatabaseProvider)
      .conversationsDao
      .watchConversationById(conversationId)
      .map((row) => row?.muteUntil),
);

/// Trailing value for the "Mute notifications" row (spec S2):
/// Off · Always · Until 18:30 · Until tomorrow 02:30 · Until 9 Dec.
String muteLabel(DateTime? until, DateTime now) {
  if (!FcmService.isMutedAt(until, now)) return 'Off';
  final u = until!;
  if (!u.isBefore(kMuteAlways)) return 'Always';
  final local = u.toLocal();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(local.year, local.month, local.day);
  final hm = DateFormat('HH:mm').format(local);
  if (day == today) return 'Until $hm';
  if (day == today.add(const Duration(days: 1))) return 'Until tomorrow $hm';
  return 'Until ${DateFormat('d MMM').format(local)}';
}

/// The "Mute notifications" row used by the Home sheet and the chat menu.
/// The label never changes; the trailing value carries the state (D-11:
/// a muted row unmutes in one tap).
ConversationMenuAction muteMenuAction(
  BuildContext context,
  WidgetRef ref,
  String conversationId,
  DateTime? muteUntil,
) {
  final muted = FcmService.isMutedAt(muteUntil, DateTime.now());
  final label = muteLabel(muteUntil, DateTime.now());
  return ConversationMenuAction(
    label: 'Mute notifications',
    icon: muted ? Icons.notifications_off : Icons.notifications_off_outlined,
    trailing: label,
    semanticsLabel: muted
        ? 'Unmute notifications, muted ${label == 'Always' ? 'always' : label.toLowerCase()}'
        : 'Mute notifications',
    callback: () => onMuteTap(context, ref, conversationId, muteUntil),
  );
}

/// Muted → unmute at once; not muted → the duration sheet (S3).
void onMuteTap(
  BuildContext context,
  WidgetRef ref,
  String conversationId,
  DateTime? muteUntil,
) {
  if (FcmService.isMutedAt(muteUntil, DateTime.now())) {
    unawaited(setMute(context, ref, conversationId, null, previous: muteUntil));
    return;
  }
  showActionSheet(
    context: context,
    haptic: false,
    actions: [
      ConversationMenuAction(
        label: 'For 8 hours',
        icon: Icons.schedule,
        semanticsLabel: 'Mute for 8 hours',
        callback: () => unawaited(setMute(context, ref, conversationId,
            DateTime.now().add(const Duration(hours: 8)))),
      ),
      ConversationMenuAction(
        label: 'For 1 week',
        icon: Icons.date_range_outlined,
        semanticsLabel: 'Mute for 1 week',
        callback: () => unawaited(setMute(context, ref, conversationId,
            DateTime.now().add(const Duration(days: 7)))),
      ),
      ConversationMenuAction(
        label: 'Always',
        icon: Icons.notifications_off_outlined,
        semanticsLabel: 'Mute always',
        callback: () =>
            unawaited(setMute(context, ref, conversationId, kMuteAlways)),
      ),
    ],
  );
}

/// Writes the mute (null = unmute), clears the tray entry on mute (D-7)
/// and shows the toast with Undo.
Future<void> setMute(
  BuildContext context,
  WidgetRef ref,
  String conversationId,
  DateTime? until, {
  DateTime? previous,
}) async {
  // The row may rebuild away before Undo is tapped (as the pin toggle).
  final container = ProviderScope.containerOf(context, listen: false);
  final dao = container.read(appDatabaseProvider).conversationsDao;
  try {
    await dao.setMuteUntil(conversationId, until);
    container.invalidate(conversationsProvider);
    if (until != null) {
      unawaited(FcmService.cancelChatNotification(conversationId));
    }
    if (!context.mounted) return;
    showToast(
      context,
      switch (until) {
        null => 'Unmuted',
        _ when !until.isBefore(kMuteAlways) => 'Muted',
        _ when until.difference(DateTime.now()).inHours >= 24 =>
          'Muted for 1 week',
        _ => 'Muted for 8 hours',
      },
      onUndo: () async {
        await dao.setMuteUntil(conversationId, previous);
        container.invalidate(conversationsProvider);
      },
    );
  } catch (_) {
    if (!context.mounted) return;
    showToast(context, 'Couldn’t update mute.', error: true);
  }
}
