import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_button.dart';
import '../../../domain/entities/group_invite.dart';
import '../../chat/message_offline_policy.dart' show kOfflineActionHint;
import 'request_card.dart';

class GroupInviteCard extends StatelessWidget {
  const GroupInviteCard({
    super.key,
    required this.invite,
    required this.locked,
    required this.offline,
    required this.onAccept,
    required this.onDecline,
    this.busyAction,
  });

  final GroupInvite invite;
  final bool locked;
  final bool offline;
  final VoidCallback onAccept;
  final VoidCallback onDecline;
  final RequestAction? busyAction;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final groupName = _groupName(invite.conversationName);
    final inviterName = invite.invitedBy.displayName.trim();
    final meta = inviterName.isEmpty
        ? 'You were invited to join'
        : '${_displayName(inviterName)} invited you to join';
    final semanticInviter = inviterName.isEmpty ? 'Someone' : inviterName;
    final members = groupInviteMembersLine(invite.memberNames);
    final semanticLabel = 'Group invite to $groupName, from $semanticInviter'
        '${members == null ? '' : ', $members'}';
    final disabled = locked || offline;

    return Semantics(
      container: true,
      label: semanticLabel,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Container(
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
            boxShadow: WarmPopTokens.cardShadow(t.shadow),
          ),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  children: [
                    ExcludeSemantics(
                      child: _GroupAvatar(initials: initialsOf(groupName)),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            groupName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: t.ink,
                              fontSize: AppType.body,
                              height: 22 / AppType.body,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: t.inkSoft,
                              fontSize: AppType.subheadline,
                              height: 20 / AppType.subheadline,
                            ),
                          ),
                          if (members != null)
                            Text(
                              members,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: t.inkSoft,
                                fontSize: AppType.footnote,
                                height: 18 / AppType.footnote,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Opacity(
                  opacity: offline ? .38 : 1,
                  child: Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          button: true,
                          label: 'Decline, $groupName',
                          child: AppButton(
                            onPressed: disabled ? null : onDecline,
                            variant: AppButtonVariant.secondary,
                            busy: busyAction == RequestAction.decline,
                            child: const Text('Decline'),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Semantics(
                          button: true,
                          label: 'Accept, $groupName',
                          child: AppButton(
                            onPressed: disabled ? null : onAccept,
                            variant: AppButtonVariant.tonal,
                            busy: busyAction == RequestAction.accept,
                            child: const Text('Accept'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (offline)
                  Align(
                    alignment: Alignment.centerRight,
                    child: Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        kOfflineActionHint,
                        style: TextStyle(
                          fontSize: AppType.footnote,
                          height: 18 / AppType.footnote,
                          color: t.inkSoft,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GroupAvatar extends StatelessWidget {
  const _GroupAvatar({required this.initials});

  final String initials;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        AppAvatar(initials: initials, radius: 26),
        Positioned(
          right: -2,
          bottom: -2,
          // D1: the Home group badge, sized for a 52 dp avatar.
          child: Container(
            width: 20,
            height: 20,
            decoration: BoxDecoration(
              color: t.bg,
              shape: BoxShape.circle,
              border: Border.all(color: t.line),
            ),
            child: Icon(AppIcons.groupOn, size: 12, color: t.inkSoft),
          ),
        ),
      ],
    );
  }
}

/// Signal P5 (§9 invites): who is in the group, from its chain.
String? groupInviteMembersLine(List<String> names) {
  final n = names.where((x) => x.trim().isNotEmpty).toList();
  if (n.isEmpty) return null;
  if (n.length <= 3) return 'Members: ${n.join(', ')}';
  return 'Members: ${n.take(2).join(', ')} and ${n.length - 2} others';
}

String _groupName(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? 'Group' : trimmed;
}

String _displayName(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? 'Someone' : trimmed;
}
