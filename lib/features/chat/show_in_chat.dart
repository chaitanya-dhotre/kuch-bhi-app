import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/router/app_router.dart';
import '../../domain/entities/conversation.dart';
import '../home/message_search.dart' show pendingChatJumpProvider;

/// The chat (its id) that should open its search next. Works like
/// [pendingChatJumpProvider]: the chat reads it once and clears it.
final pendingChatSearchProvider = StateProvider<String?>((_) => null);

/// Goes to [conv] and shows [messageId] there (its id on this phone or on the
/// server), or opens the chat's search when that is null.
///
/// A chat already open under this page takes the request at once and closes
/// what lies over it. Otherwise the chat opens and picks it up; [close] takes
/// this page away first.
void showInChat(
  BuildContext context,
  WidgetRef ref,
  Conversation conv, {
  String? messageId,
  bool close = false,
}) {
  final bool taken;
  if (messageId == null) {
    final search = ref.read(pendingChatSearchProvider.notifier);
    search.state = conv.id;
    taken = search.state == null;
  } else {
    final jump = ref.read(pendingChatJumpProvider.notifier);
    jump.state = (conversationId: conv.id, localId: messageId);
    taken = jump.state == null;
  }
  if (taken) return;
  final router = GoRouter.maybeOf(context);
  if (close) Navigator.of(context).pop();
  router?.push(AppRoutes.chat, extra: conv);
}
