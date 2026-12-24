import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/decrypt/body_cache.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/utils/app_haptic.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_dialog.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../domain/entities/conversation.dart';
import '../../../domain/entities/message.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../../infrastructure/repositories/message_repository_impl.dart';
import '../message_offline_policy.dart';
import '../providers/chat_provider.dart';
import '../providers/message_body_provider.dart';
import '../../share/send_to.dart' show forwardable;
import '../../share/share_target_screen.dart' show forwardWithPicker;
import '../../../core/theme/tokens.dart';
import 'focused_message.dart';
import 'message_info_sheet.dart';
import 'reaction_picker.dart';

/// The chat's multi-select delete: one confirm naming the count, in the
/// single "Delete for me" wording, then [delete] per message. False =
/// cancelled, nothing deleted.
Future<bool> confirmAndDeleteForMe(
  BuildContext context,
  List<String> localIds,
  Future<void> Function(String localId) delete,
) async {
  final one = localIds.length == 1;
  final ok = await showConfirmDialog(
    context: context,
    title: one ? 'Delete message?' : 'Delete ${localIds.length} messages?',
    body: one
        ? 'This message will be deleted for you only.'
        : 'These messages will be deleted for you only.',
    confirmLabel: 'Delete',
    confirmIcon: AppIcons.delete,
    destructive: true,
  );
  if (!ok) return false;
  for (final id in localIds) {
    await delete(id);
  }
  return true;
}

/// A row displayed by [showConversationMenu].
///
/// [callback] is the canonical callback name. [onTap] is accepted as a
/// convenience alias for call sites that build actions alongside [ListTile]
/// widgets. Exactly one callback must be supplied.
class ConversationMenuAction {
  const ConversationMenuAction({
    required this.label,
    required this.icon,
    VoidCallback? callback,
    VoidCallback? onTap,
    this.trailing,
    this.enabled = true,
    this.destructive = false,
    String? semanticsLabel,
    String? semantics,
  }) : assert(
         callback != null || onTap != null,
         'ConversationMenuAction requires callback or onTap',
       ),
       _callback = callback ?? onTap,
       semanticsLabel = semanticsLabel ?? semantics;

  final String label;
  final IconData icon;
  final VoidCallback? _callback;
  VoidCallback get callback => _callback!;
  VoidCallback get onTap => callback;
  final String? trailing;
  final bool enabled;

  /// Registry C4b: an error ICON with an INK label (error-coloured text
  /// fails 4.5:1 on light surfaces — foundation C4).
  final bool destructive;
  final String? semanticsLabel;

  /// Alias for callers that prefer the shorter semantics property name.
  String? get semantics => semanticsLabel;

  VoidCallback get invoke => callback;
}

/// W8 / D-5: the focused message. [anchor] + [bubble] are the long-pressed
/// bubble's rect on screen and a copy of it; completes once the overlay is
/// fully gone.
Future<void> showMessageMenu({
  required BuildContext context,
  required WidgetRef ref,
  required Message message,
  required bool isMine,
  required String senderName,
  List<Message>? album,
  VoidCallback? onSelect,
  Rect? anchor,
  Widget? bubble,
}) {
  appHaptic(HapticsType.light);
  return showFocusedMessage(
    context: context,
    builder: (_) => _ContextSheet(
      message: message,
      album: album,
      isMine: isMine,
      senderName: senderName,
      onSelect: onSelect,
      parentRef: ref,
      hostContext: context,
      anchor: anchor,
      bubble: bubble,
    ),
  );
}

/// Registry C4a — the shared action sheet.
///
/// Owns presentation and action dispatch only: navigation and provider
/// mutations stay in the supplied action callbacks. [showConversationMenu]
/// (Home long-press) is a thin caller of this, so both surfaces share ONE
/// chrome.
///
/// The optional key parameters exist so existing call sites (and their
/// tests) keep addressing the same widgets; they default to generic keys.
/// [haptic] is for long-press openers; a button-opened sheet passes false.
void showActionSheet({
  required BuildContext context,
  Widget? header,
  required List<ConversationMenuAction> actions,
  Key? sheetKey,
  Key? handleKey,
  Key? previewKey,
  bool haptic = true,
}) {
  if (haptic) appHaptic(HapticsType.medium);
  showAppSheet<void>(
    context: context,
    useRootNavigator: true,
    builder: (_) => _ActionSheet(
      sheetKey: sheetKey ?? const Key('action-sheet'),
      handleKey: handleKey ?? const Key('action-sheet-handle'),
      previewKey: previewKey,
      header: header,
      actions: actions,
    ),
  );
}

/// Opens the reusable conversation action sheet used by Home long-presses.
///
/// The sheet intentionally owns only shared presentation and action dispatch.
/// Navigation and provider mutations stay in the supplied action callbacks.
void showConversationMenu({
  required BuildContext context,
  required WidgetRef ref,
  required Conversation conversation,
  required Object preview,
  required List<ConversationMenuAction> actions,
}) {
  final name = conversation.displayName;
  showActionSheet(
    context: context,
    sheetKey: const Key('conversation-context-menu'),
    handleKey: const Key('conversation-menu-handle'),
    previewKey: const Key('conversation-menu-preview'),
    header: _previewRow(
      context,
      avatar: AppAvatar(
        url: conversation.avatarUrl,
        initials: initialsOf(name),
        radius: 20,
      ),
      avatarKey: const Key('conversation-menu-preview-avatar'),
      name: name,
      nameKey: const Key('conversation-menu-preview-name'),
      preview: _conversationPreview(context, preview),
    ),
    actions: actions,
  );
}

class _ActionSheet extends StatelessWidget {
  const _ActionSheet({
    required this.sheetKey,
    required this.handleKey,
    required this.previewKey,
    required this.header,
    required this.actions,
  });

  final Key sheetKey;
  final Key handleKey;
  final Key? previewKey;
  final Widget? header;
  final List<ConversationMenuAction> actions;

  @override
  Widget build(BuildContext context) {
    final h = header;
    return AppSheetChrome(
      key: sheetKey,
      handleKey: handleKey,
      // F2: the divider comes with the header; none without one.
      header: h == null || previewKey == null
          ? h
          : KeyedSubtree(key: previewKey, child: h),
      children: [
        for (var i = 0; i < actions.length; i++)
          _conversationActionTile(context, actions[i], i),
      ],
    );
  }

  Widget _conversationActionTile(
    BuildContext context,
    ConversationMenuAction action,
    int index,
  ) {
    return SheetActionRow(
      key: ValueKey('conversation-menu-action-$index'),
      icon: action.icon,
      // Registry C4b: destructive rows get an error icon and an INK label.
      destructive: action.destructive,
      label: action.label,
      onTap: () {
        Navigator.of(context).pop();
        action.invoke();
      },
      trailing: action.trailing,
      enabled: action.enabled,
      semanticsLabel: action.semanticsLabel,
    );
  }
}

/// The avatar + name + preview row shared by the conversation and message
/// sheets (keys preserved so existing tests keep addressing them).
Widget _previewRow(
  BuildContext context, {
  required Widget avatar,
  Key? avatarKey,
  required String name,
  required Key nameKey,
  required Widget preview,
}) {
  final avatarWidget =
      avatarKey == null ? avatar : KeyedSubtree(key: avatarKey, child: avatar);
  return Row(
    crossAxisAlignment: CrossAxisAlignment.center,
    children: [
      avatarWidget,
      const SizedBox(width: 12),
      Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              name,
              key: nameKey,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: context.t.ink,
                fontSize: AppType.body,
                height: 22 / AppType.body,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            // A minimum, not a fixed height: 200% text must not clip (B4).
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 20),
              child: Align(
                alignment: Alignment.centerLeft,
                child: preview,
              ),
            ),
          ],
        ),
      ),
    ],
  );
}

Widget _conversationPreview(BuildContext context, Object preview) {
  if (preview is Widget) return preview;
  return Text(
    preview.toString(),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: context.t.inkSoft),
  );
}

class _ContextSheet extends ConsumerWidget {
  const _ContextSheet({
    required this.message,
    required this.isMine,
    required this.senderName,
    required this.parentRef,
    required this.hostContext,
    this.album,
    this.onSelect,
    this.anchor,
    this.bubble,
  });

  final Message message;

  /// The chat's context: lives on after the overlay closes (Forward's toast).
  final BuildContext hostContext;
  final Rect? anchor;
  final Widget? bubble;

  /// 12.5 F1: an album's rows in order; [message] is its cover. Null for a
  /// single message.
  final List<Message>? album;
  final bool isMine;
  final String senderName;
  final WidgetRef parentRef;
  final VoidCallback? onSelect;

  void _afterAction(BuildContext context) {
    Navigator.of(context).pop();
    // Invalidate pinned cache so UI refreshes immediately
    // Reactions are now reactive via StreamProvider, no manual invalidation needed
    parentRef.invalidate(pinnedMessagesProvider(message.conversationId));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final repo = ref.read(messageRepositoryProvider);
    final body =
        bodyCache.get(message.localId) ??
        ref.watch(messageBodyProvider(message.localId)).valueOrNull ??
        '';
    // P4 (user ruling 2): defined-offline gating. Unwired actions (pin,
    // delete-for-everyone) render disabled with a hint offline —
    // never a silent no-op. Loading/error → online (fail-safe: controls
    // stay enabled when the signal is unknown).
    final isOnline = ref.watch(isOnlineProvider).value ?? true;

    // 12.5 F1: an album's actions split between its cover (react, reply,
    // pin) and every row (star, delete, cancel the unsent ones).
    final rows = album ?? const <Message>[];
    final isAlbum = album != null && album!.length > 1;
    final allStarred = isAlbum && rows.every((m) => m.isStarred);
    final canDeleteEveryone =
        isAlbum ? isMine && rows.any((m) => m.serverId != null)
            : isMine && message.serverId != null;
    final unsent = isAlbum && isMine
        ? rows
              .where((m) => !const {'sent', 'delivered', 'read'}.contains(m.status))
              .toList()
        : const <Message>[];

    final t = context.t;
    // W8 C / D-6: Forward through Part 4's Send to picker.
    final toForward = [
      for (final m in isAlbum ? rows : [message])
        if (forwardable(m)) m,
    ];

    // W8: the emoji bar above the bubble. Offline-first: a tap is queued.
    final bar = DecoratedBox(
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusPill),
        border: Border.all(color: t.line),
        boxShadow: WarmPopTokens.cardShadow(t.shadow),
      ),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Wrap(
          key: const Key('message-menu-reaction-row'),
          spacing: 4,
          runSpacing: 4,
          children: [
            for (final emoji in kQuickReactions)
              _reactionCircle(
                context,
                key: ValueKey('message-menu-reaction-$emoji'),
                label: emoji,
                onTap: () async {
                  if (message.serverId != null) {
                    await repo.addReaction(message.serverId!, emoji);
                  }
                  if (context.mounted) _afterAction(context);
                },
                child: Text(
                  emoji,
                  textScaler: TextScaler.noScaling,
                  style: const TextStyle(fontSize: 22),
                ),
              ),
            _reactionPickerButton(
              context,
              onTap: () => _showReactionPicker(context, ref),
            ),
          ],
        ),
      ),
    );

    return FocusedMessageLayout(
      isMine: isMine,
      anchor: anchor,
      bubble: bubble,
      menuKey: const Key('message-context-menu'),
      bar: bar,
      rows: (selectText) => [
        // W8 §4: TalkBack's first stop in the list.
        if (MediaQuery.accessibleNavigationOf(context))
          _tile(
            AppIcons.close,
            'Close',
            () => Navigator.of(context).pop(),
            key: const Key('message-menu-close'),
          ),

        _tile(AppIcons.reply, 'Reply', () {
          parentRef
              .read(replyProvider(message.conversationId).notifier)
              .state = message;
          Navigator.of(context).pop();
        }, key: const Key('message-menu-reply')),

        if (toForward.isNotEmpty)
          _tile(AppIcons.forward, 'Forward', () {
            Navigator.of(context).pop();
            if (hostContext.mounted) {
              unawaited(forwardWithPicker(hostContext, toForward));
            }
          }, key: const Key('message-menu-forward')),

        if (onSelect != null)
          _tile(AppIcons.select, 'Select', () {
            onSelect!.call();
            Navigator.of(context).pop();
          }, key: const Key('message-menu-select')),

        // J2.4.1: a sticker's body is its wire id, not text to copy.
        if (!isAlbum && body.isNotEmpty && message.type != 'sticker')
          _tile(AppIcons.copy, 'Copy', () {
            Clipboard.setData(ClipboardData(text: body));
            _afterAction(context);
            showToast(context, 'Copied');
          }, key: const Key('message-menu-copy')),

        // Wave 6: a part of it, picked in the lifted message itself.
        if (selectText != null &&
            !isAlbum &&
            message.type == 'text' &&
            body.isNotEmpty)
          _tile(
            AppIcons.font,
            'Select text',
            selectText,
            key: const Key('message-menu-select-text'),
          ),

        // W8 C: who has read it, for your own sent message.
        if (!isAlbum &&
            isMine &&
            message.serverId != null &&
            !message.isDeletedForEveryone)
          _tile(
            AppIcons.info,
            'Info',
            () {
              Navigator.of(context).pop();
              showMessageInfo(context, message);
            },
            enabled: isOnline,
            key: const Key('message-menu-info'),
          ),

        _tile(
          allStarred ? AppIcons.starOn : AppIcons.star,
          allStarred ? 'Unstar' : 'Star',
          () async {
            if (isAlbum) {
              // 12.8 decision 12: paced server writes, not 20 at once.
              await repo.setStarred([
                for (final row in rows)
                  if (allStarred || !row.isStarred) row.localId,
              ], !allStarred);
            } else {
              await repo.toggleStar(message.localId);
            }
            if (context.mounted) _afterAction(context);
          },
          key: const Key('message-menu-star'),
        ),

        _tile(
          message.isPinned ? AppIcons.pinOn : AppIcons.pin,
          message.isPinned ? 'Unpin' : 'Pin',
          () async {
            try {
              await repo.togglePin(
                message.localId,
                message.conversationId,
                !message.isPinned,
              );
              if (context.mounted) _afterAction(context);
            } on StateError catch (e) {
              if (context.mounted) {
                Navigator.of(context).pop();
                showToast(context, e.message, error: true);
              }
            }
          },
          // P4: pin reverts from server truth on next fetch — offline it
          // would look applied then silently disappear. Disable + hint.
          enabled: isMessageActionEnabled(
            MessageAction.pin,
            isOnline: isOnline,
          ),
          key: const Key('message-menu-pin'),
        ),

        _tile(
          AppIcons.delete,
          'Delete for me',
          () async {
            if (isAlbum) {
              final ok = await confirmAndDeleteForMe(
                context,
                [for (final row in rows) row.localId],
                (id) => repo.deleteMessage(id),
              );
              if (!ok) return;
            } else {
              final confirmed = await _confirmDelete(
                context,
                'This message will be deleted for you only.',
              );
              if (!confirmed) return;
              await repo.deleteMessage(message.localId);
            }
            if (context.mounted) _afterAction(context);
          },
          destructive: true,
          key: const Key('message-menu-delete-me'),
        ),

        if (canDeleteEveryone)
          _tile(
            AppIcons.delete,
            'Delete for everyone',
            () async {
              if (isAlbum) {
                final ok = await showConfirmDialog(
                  context: context,
                  title: 'Delete ${rows.length} messages?',
                  body:
                      'These messages will be deleted for everyone in this chat.',
                  confirmLabel: 'Delete',
                  confirmIcon: AppIcons.delete,
                  destructive: true,
                );
                if (!ok) return;
                for (final row in rows) {
                  await repo.deleteMessage(row.localId, forEveryone: true);
                }
              } else {
                final confirmed = await _confirmDelete(
                  context,
                  'This message will be deleted for everyone in this chat.',
                );
                if (!confirmed) return;
                await repo.deleteMessage(
                  message.localId,
                  forEveryone: true,
                );
              }
              if (context.mounted) _afterAction(context);
            },
            destructive: true,
            // P4: delete-for-everyone is server-first; offline the local
            // mark is reverted by the next fetch. Disable + hint.
            enabled: isMessageActionEnabled(
              MessageAction.deleteForEveryone,
              isOnline: isOnline,
            ),
            key: const Key('message-menu-delete-all'),
          ),

        // 12.5 B9/F1: while any own item is unsent, the rest can be
        // cancelled in one go; already-sent items stay.
        if (unsent.isNotEmpty)
          _tile(
            AppIcons.cancelSending,
            'Cancel sending',
            () async {
              for (final row in unsent) {
                await repo.cancelMediaUpload(row.localId);
              }
              if (context.mounted) {
                Navigator.of(context).pop();
                showToast(context, 'Upload cancelled');
              }
            },
            key: const Key('message-menu-cancel-sending'),
          ),
      ],
    );
  }

  Future<bool> _confirmDelete(BuildContext context, String body) {
    return showConfirmDialog(
      context: context,
      title: 'Delete message?',
      body: body,
      confirmLabel: 'Delete',
      confirmIcon: AppIcons.delete,
      destructive: true,
    );
  }

  /// A 48 reaction circle (the tap floor), a button named by [label].
  Widget _reactionCircle(
    BuildContext context, {
    required Key key,
    required String label,
    required VoidCallback onTap,
    required Widget child,
    bool outlined = false,
  }) {
    final t = context.t;
    return Semantics(
      button: true,
      label: label,
      // excludeSemantics drops the child's tap; give it back here.
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        key: key,
        onTap: onTap,
        child: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: outlined ? t.surface : t.surface2,
            border: outlined ? Border.all(color: t.line) : null,
            shape: BoxShape.circle,
          ),
          child: Center(child: child),
        ),
      ),
    );
  }

  Widget _reactionPickerButton(
    BuildContext context, {
    required VoidCallback onTap,
  }) {
    return _reactionCircle(
      context,
      key: const Key('message-menu-reaction-add'),
      label: 'More reactions',
      outlined: true,
      onTap: onTap,
      child: Icon(AppIcons.add, size: 22, color: context.t.inkSoft),
    );
  }

  Future<void> _showReactionPicker(BuildContext context, WidgetRef ref) async {
    final selected = await showReactionPicker(context);
    if (selected == null || message.serverId == null) return;
    await ref
        .read(messageRepositoryProvider)
        .addReaction(message.serverId!, selected);
    if (context.mounted) _afterAction(context);
  }

  Widget _tile(
    IconData icon,
    String label,
    VoidCallback onTap, {
    Key? key,
    bool destructive = false,
    bool enabled = true,
  }) {
    return SheetActionRow(
      key: key,
      // P4 defined-offline: disabled tiles show the hint instead of a
      // silent no-op (user ruling 2).
      icon: icon,
      label: label,
      onTap: onTap,
      trailing: enabled ? null : kOfflineActionHint,
      destructive: destructive,
      enabled: enabled,
    );
  }
}
