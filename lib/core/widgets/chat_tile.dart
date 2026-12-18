import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:intl/intl.dart';
import '../theme/tokens.dart';
import '../utils/app_haptic.dart';
import 'app_avatar.dart';
import 'app_badge.dart';
import 'change_motion.dart';

/// One swipe action on a [ChatTile] (widget sweep D-2): an icon and a word
/// under the card while it slides, and the same action for TalkBack.
class ChatTileSwipeAction {
  const ChatTileSwipeAction({
    required this.icon,
    required this.label,
    required this.semanticsLabel,
    required this.onTrigger,
  });

  final IconData icon;

  /// The short word shown next to the icon ("Unread", "Pin").
  final String label;

  /// The TalkBack action name ("Mark as unread", "Pin conversation").
  final String semanticsLabel;
  final VoidCallback onTrigger;
}

/// A row's time: today HH:mm, then Yesterday, a weekday, a date.
String chatTileTime(DateTime dateTime) {
  final now = DateTime.now().toLocal();
  final local = dateTime.toLocal();
  final today = DateTime(now.year, now.month, now.day);
  final date = DateTime(local.year, local.month, local.day);
  final dayDelta = today.difference(date).inDays;
  if (dayDelta == 0) return DateFormat('HH:mm').format(local);
  if (dayDelta == 1) return 'Yesterday';
  if (dayDelta > 1 && dayDelta < 7) return DateFormat('EEE').format(local);
  if (local.year != now.year) return DateFormat('dd/MM/yyyy').format(local);
  return DateFormat('dd/MM').format(local);
}

/// Home list row (spec component set: ChatTile).
///
/// The row is intentionally shared by conversation and friend faces. Home
/// supplies the optional presence/pin state while preview derivation remains
/// in [ConversationPreviewText].
class ChatTile extends StatelessWidget {
  const ChatTile({
    super.key,
    required this.title,
    required this.subtitle,
    this.subtitleWidget,
    this.avatarUrl,
    this.time,
    this.unreadCount = 0,
    this.subtitleColor,
    this.isGroup = false,
    this.isPinned = false,
    this.isMuted = false,
    this.isOnline,
    this.semanticSubtitle,
    this.onTap,
    this.onLongPress,
    this.heroId,
    this.flashKey,
    this.swipeRight,
    this.swipeLeft,
    this.selected,
  });

  /// W8b: non-null draws a round check on the right (filled when true),
  /// always there so picking never moves the row's text.
  final bool? selected;

  /// D-2: a swipe to the right (Home: mark read / unread).
  final ChatTileSwipeAction? swipeRight;

  /// D-2: a swipe to the left (Home: pin / unpin).
  final ChatTileSwipeAction? swipeLeft;

  /// Motion B3: the conversation id; its avatar (with badge) and name fly
  /// to the chat's app bar.
  final String? heroId;

  /// Motion D1: a change (the newest message's time) flashes the row,
  /// cross-fades the preview and pops the badge. Null = never.
  final Object? flashKey;
  final String title;
  final String subtitle;

  /// T9: when provided, renders INSTEAD of the [subtitle] string — the
  /// conversation list feeds it `ConversationPreviewText` (provider-driven
  /// placeholder → fill). String callers (friends tiles, tests) unchanged.
  final Widget? subtitleWidget;
  final String? avatarUrl;
  final String? time;
  final int unreadCount;
  final Color? subtitleColor;
  final bool isGroup;
  final bool isPinned;

  /// Mute spec S1: a muted bell after the name and a grey badge; the time
  /// and the badge never move.
  final bool isMuted;
  final bool? isOnline;

  /// Optional stable text for the merged accessibility label. The visible
  /// subtitle can be a decrypting/provider-backed widget, so callers may pass
  /// the law-prescribed fallback while that widget resolves.
  final String? semanticSubtitle;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final unread = unreadCount > 0;
    final semanticParts = <String>[title];
    final semanticText = semanticSubtitle ?? subtitle;
    if (semanticText.isNotEmpty) semanticParts.add(semanticText);
    if (isOnline == true && semanticText != 'Online') {
      semanticParts.add('Online');
    }
    if (time != null && time!.isNotEmpty) semanticParts.add(time!);
    if (unread) semanticParts.add('$unreadCount unread');
    if (isPinned) semanticParts.add('pinned');
    if (isMuted) semanticParts.add('muted');

    final actionable = onTap != null || onLongPress != null;
    return Semantics(
      container: true,
      button: actionable,
      selected: selected,
      label: semanticParts.join(', '),
      onTap: onTap,
      onLongPress: onLongPress,
      customSemanticsActions: {
        for (final a in [?swipeRight, ?swipeLeft])
          CustomSemanticsAction(label: a.semanticsLabel): a.onTrigger,
      },
      child: ExcludeSemantics(
        child: _swipe(
          context,
          FlashOnChange(
            trigger: flashKey,
            builder: (context, flash) => Material(
              color: Color.lerp(
                t.surface,
                Theme.of(context).brightness == Brightness.light
                    ? WarmPopTokens.primary50
                    : t.accentSoft,
                flash,
              ),
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
              child: InkWell(
                borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
                onTap: onTap,
                onLongPress: onLongPress,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 0,
                    ),
                    minVerticalPadding: 0,
                    trailing: selected == null
                        ? null
                        : Icon(
                            selected!
                                ? Icons.check_circle
                                : Icons.radio_button_unchecked,
                            size: 24,
                            color: selected! ? t.accent : t.inkFaint,
                          ),
                    leading: _hero(
                      heroId == null ? null : chatAvatarHeroTag(heroId!),
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          AppAvatar(
                            url: avatarUrl,
                            initials: nameInitials(title),
                            radius: 20,
                          ),
                          if (isGroup)
                            Positioned(
                              right: -3,
                              bottom: -3,
                              child: Container(
                                width: 17,
                                height: 17,
                                decoration: BoxDecoration(
                                  color: t.bg,
                                  shape: BoxShape.circle,
                                  // B4: the A2 avatar ring colour.
                                  border: Border.all(color: t.line),
                                ),
                                child: Icon(
                                  Icons.group,
                                  size: 9,
                                  color: t.inkSoft,
                                ),
                              ),
                            )
                          else if (isOnline == true)
                            Positioned(
                              right: -1,
                              bottom: -1,
                              child: Container(
                                width: 11,
                                height: 11,
                                decoration: BoxDecoration(
                                  color: t.success,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: t.surface,
                                    width: 2.5,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    title: Row(
                      children: [
                        if (isPinned) ...[
                          Icon(Icons.push_pin, size: 12, color: t.inkFaint),
                          const SizedBox(width: 4),
                        ],
                        Expanded(
                          child: Row(
                            children: [
                              Flexible(
                                child: _hero(
                                  heroId == null
                                      ? null
                                      : chatNameHeroTag(heroId!),
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w700,
                                      color: t.ink,
                                    ),
                                  ),
                                ),
                              ),
                              if (isMuted) ...[
                                const SizedBox(width: 4),
                                Icon(
                                  Icons.notifications_off_outlined,
                                  key: const ValueKey('chat-tile-muted'),
                                  size: 13,
                                  color: t.inkFaint,
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (time != null)
                          Text(
                            time!,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: unread
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              // Calm-rest B1: the badge is the row's only marigold.
                              color: unread ? t.ink : t.inkSoft,
                            ),
                          ),
                      ],
                    ),
                    subtitle: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: AnimatedSwitcher(
                            duration: motionOf(context, WarmPopTokens.motionFast),
                            layoutBuilder: (current, previous) => Stack(
                              alignment: AlignmentDirectional.centerStart,
                              children: [...previous, ?current],
                            ),
                            child: KeyedSubtree(
                              key: ValueKey(flashKey),
                              child:
                                  subtitleWidget ??
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: unread
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                      color:
                                          subtitleColor ??
                                          (unread ? t.ink : t.inkSoft),
                                    ),
                                  ),
                            ),
                          ),
                        ),
                        if (unreadCount > 0)
                          PopOnChange(
                            value: unreadCount,
                            child: AppBadge(
                              count: unreadCount,
                              // Mute spec D-5: same size, grey fill.
                              color: isMuted ? t.inkFaint : null,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// D-2: the card slides over an action drawn inside its own radius. A
  /// release past a quarter of the width runs the action and the card
  /// springs back (the row never leaves the list).
  Widget _swipe(BuildContext context, Widget card) {
    final right = swipeRight;
    final left = swipeLeft;
    if (right == null && left == null) return card;
    return ClipRRect(
      borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
      child: Dismissible(
        key: ValueKey('chat-tile-swipe-${heroId ?? title}'),
        direction: right != null && left != null
            ? DismissDirection.horizontal
            : right != null
            ? DismissDirection.startToEnd
            : DismissDirection.endToStart,
        dismissThresholds: const {
          DismissDirection.startToEnd: .25,
          DismissDirection.endToStart: .25,
        },
        onUpdate: (d) {
          if (d.reached && !d.previousReached) {
            appHaptic(HapticsType.selection);
          }
        },
        confirmDismiss: (direction) async {
          (direction == DismissDirection.startToEnd ? right : left)
              ?.onTrigger();
          return false;
        },
        background: right == null
            ? const SizedBox.shrink()
            : _SwipeBackground(action: right, alignStart: true),
        secondaryBackground: left == null
            ? null
            : _SwipeBackground(action: left, alignStart: false),
        child: card,
      ),
    );
  }

  static Widget _hero(String? tag, Widget child) =>
      tag == null ? child : ChatHero(tag: tag, child: child);
}

class _SwipeBackground extends StatelessWidget {
  const _SwipeBackground({required this.action, required this.alignStart});

  final ChatTileSwipeAction action;
  final bool alignStart;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final content = <Widget>[
      Icon(action.icon, size: 20, color: t.accentText),
      const SizedBox(width: 8),
      Flexible(
        child: Text(
          action.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: t.accentText,
          ),
        ),
      ),
    ];
    return ColoredBox(
      color: t.accentSoft,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Row(
          mainAxisAlignment: alignStart
              ? MainAxisAlignment.start
              : MainAxisAlignment.end,
          children: alignStart ? content : content.reversed.toList(),
        ),
      ),
    );
  }
}
