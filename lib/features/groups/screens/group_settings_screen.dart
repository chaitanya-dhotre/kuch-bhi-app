import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/change_motion.dart';
import '../../../core/widgets/app_dialog.dart';
import '../../../core/widgets/app_field.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/busy_spinner.dart';
import '../../../core/widgets/check_disc.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/search_field.dart';
import '../../../core/widgets/section_header.dart';
import '../../../core/widgets/settings_tile.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/widgets/photo_picker_badge.dart';
import '../../../core/widgets/skeleton.dart';
import '../../../core/widgets/status_banner.dart';
import '../../../domain/entities/conversation.dart';
import '../../../domain/entities/friendship.dart';
import '../../../domain/entities/group_invite.dart';
import '../../../domain/entities/user.dart';
import '../../../features/chat/message_offline_policy.dart';
import '../../../features/chat/providers/chat_provider.dart';
import '../../../features/chat/widgets/chat_info_cards.dart';
import '../../../features/chat/widgets/message_context_menu.dart';
import '../../../features/home/providers/friends_provider.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../providers/group_admin_provider.dart';
import '../../../services/app_config_service.dart' show p5RaisedProvider;
import '../../../services/signal_providers.dart' show groupChainViewProvider, suspendedMembersProvider;

/// Stable mutation-failure copy (R5, shared with the Requests page) — the
/// string itself lives in app_strings as `kUpdateFailedCopy`.
///
/// Remove/Leave 30s UI bound outcome (E3).
const _stillWorking = "Still working — this can take a moment.";

String _safeName(String? raw) {
  final value = (raw ?? '').trim();
  return value.isEmpty ? 'Unknown' : value;
}

/// Admin-side Group Info screen (checklist A–K).
class GroupSettingsScreen extends ConsumerStatefulWidget {
  const GroupSettingsScreen({super.key, required this.conversation});

  final Conversation conversation;

  @override
  ConsumerState<GroupSettingsScreen> createState() =>
      _GroupSettingsScreenState();
}

class _GroupSettingsScreenState extends ConsumerState<GroupSettingsScreen> {
  /// Optimistic switch value. Cleared on failure so the row snaps back to
  /// the stream value (G2).
  bool? _switchValue;
  bool _leaving = false;

  /// K3: who the last successful remove locked out (card until you leave).
  String? _rotatedFor;

  String get _cid => widget.conversation.id;

  // ── Mutation plumbing ────────────────────────────────────────────────

  /// Runs one notifier mutation with the house toast contract: success toast
  /// and optional announcement, `Still working…` on a slow-bound timeout,
  /// `Couldn't update. Try again.` on any other failure. Never renders `$e`.
  Future<bool> _guard(
    Future<bool> Function() action, {
    String? success,
    bool announce = false,
    String timeoutCopy = kUpdateFailedCopy,
    VoidCallback? onSuccess,
  }) async {
    try {
      final started = await action();
      if (!started || !mounted) return false;
      if (success != null) {
        showToast(context, success);
        if (announce) _announce(success);
      }
      onSuccess?.call();
      return true;
    } on TimeoutException {
      debugPrint('[Group] mutation hit its UI bound');
      if (mounted) showToast(context, timeoutCopy, error: true);
      return false;
    } catch (e) {
      debugPrint('[Group] mutation failed: $e');
      if (mounted) showToast(context, kUpdateFailedCopy, error: true);
      return false;
    }
  }

  void _announce(String message) {
    if (!mounted) return;
    SemanticsService.sendAnnouncement(
      View.of(context),
      message,
      Directionality.of(context),
    );
  }

  // ── Header actions ───────────────────────────────────────────────────

  Future<void> _pickPhoto() async {
    final picked = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: 512,
      maxHeight: 512,
      imageQuality: 85,
    );
    if (picked == null || !mounted) return;
    await _guard(
      () => ref
          .read(groupAdminProvider.notifier)
          .updatePhoto(_cid, iconFile: File(picked.path)),
    );
  }

  Future<void> _rename(String currentName) async {
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => _RenameDialog(currentName: currentName),
    );
    if (newName == null || !mounted) return;
    await _guard(
      () => ref.read(groupAdminProvider.notifier).rename(_cid, newName),
    );
  }

  // ── Member actions ───────────────────────────────────────────────────

  void _openMemberActions(User target) {
    final name = _safeName(target.displayName);
    final handle = target.username.trim();
    final isAdminTarget = target.groupRole == 'admin';
    final members =
        ref.read(groupMembersProvider(_cid)).valueOrNull ?? const <User>[];
    final adminCount =
        members.where((m) => m.groupRole == 'admin').length;

    showActionSheet(
      context: context,
      header: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            AppAvatar(
              url: target.avatarUrl,
              initials: initialsOf(name),
              radius: 20,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.body,
                      fontWeight: FontWeight.w600,
                      color: context.t.ink,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    handle.isEmpty
                        ? (isAdminTarget ? 'Admin' : 'Member')
                        : '$handle · ${isAdminTarget ? 'Admin' : 'Member'}',
                    style: TextStyle(fontSize: AppType.subheadline, color: context.t.inkSoft),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (!isAdminTarget)
          ConversationMenuAction(
            label: 'Make admin',
            icon: AppIcons.makeAdmin,
            callback: () => unawaited(_promote(target)),
          )
        else if (adminCount > 1)
          ConversationMenuAction(
            label: 'Remove admin',
            icon: AppIcons.removeAdmin,
            callback: () => unawaited(_demote(target)),
          ),
        ConversationMenuAction(
          label: 'Remove from group',
          icon: AppIcons.removePerson,
          destructive: true,
          callback: () => unawaited(_confirmRemove(target)),
        ),
      ],
    );
  }

  Future<void> _promote(User target) async {
    final name = _safeName(target.displayName);
    await _guard(
      () => ref.read(groupAdminProvider.notifier).promote(_cid, target.id),
      success: adminPromotedCopy(name),
    );
  }

  Future<void> _demote(User target) async {
    final name = _safeName(target.displayName);
    await _guard(
      () => ref.read(groupAdminProvider.notifier).demote(_cid, target.id),
      success: adminDemotedCopy(name),
    );
  }

  Future<void> _confirmRemove(User target) async {
    final name = _safeName(target.displayName);
    final confirmed = await showConfirmDialog(
      context: context,
      title: 'Remove from group',
      body: 'Remove $name from the group?',
      confirmLabel: 'Remove',
      confirmIcon: AppIcons.removePerson,
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    await _guard(
      () => ref.read(groupAdminProvider.notifier).remove(_cid, target.id),
      success: '$name removed',
      announce: true,
      timeoutCopy: _stillWorking,
      onSuccess: () => setState(() => _rotatedFor = name),
    );
  }

  Future<void> _confirmLeave() async {
    final members =
        ref.read(groupMembersProvider(_cid)).valueOrNull ?? const <User>[];
    final myId = ref.read(currentUserIdProvider).asData?.value ?? '';
    final admins = members.where((m) => m.groupRole == 'admin').toList();
    final others = members.where((m) => m.id != myId).toList();

    // Read-only mirror of leaveGroup's sole-admin promotion rule: the
    // earliest-joined other member inherits the role (E4 SHOULD).
    String? nextAdminName;
    if (admins.length == 1 &&
        admins.firstOrNull?.id == myId &&
        others.isNotEmpty) {
      final next = others.reduce((a, b) => a.createdAt.isBefore(b.createdAt)
          ? a
          : b);
      nextAdminName = _safeName(next.displayName);
    }

    final confirmed = await showConfirmDialog(
      context: context,
      title: 'Leave group?',
      body: nextAdminName == null
          ? 'You will lose access to this group and its messages.'
          : 'You will lose access to this group and its messages.\n'
              '$nextAdminName will become the admin.',
      confirmLabel: 'Leave',
      confirmIcon: AppIcons.signOut,
      destructive: true,
    );
    if (confirmed != true || !mounted) return;
    setState(() => _leaving = true);
    await _guard(
      () => ref.read(groupAdminProvider.notifier).leave(_cid),
      timeoutCopy: _stillWorking,
      onSuccess: () {
        if (mounted) Navigator.of(context).pop(); // back to ChatScreen
      },
    );
    if (mounted && _leaving) setState(() => _leaving = false);
  }

  // ── Invites ──────────────────────────────────────────────────────────

  Future<void> _cancelInvite(PendingGroupInvite invite) async {
    await _guard(
      () => ref
          .read(groupAdminProvider.notifier)
          .cancelInvite(_cid, invite.inviteId),
    );
  }

  Future<void> _reInvite(PendingGroupInvite invite) async {
    await _guard(
      () => ref
          .read(groupAdminProvider.notifier)
          .reInvite(_cid, invite.user.id),
      success: 'Invite sent',
    );
  }

  void _openAddSheet(Iterable<User> members) {
    showAppSheet<void>(
      context: context,
      builder: (_) => _AddMembersSheet(
        conversationId: _cid,
        existingMemberIds: members.map((m) => m.id).toSet(),
      ),
    );
  }

  // ── Settings ─────────────────────────────────────────────────────────

  Future<void> _toggleSwitch(bool value) async {
    final previous = _switchValue;
    setState(() => _switchValue = value);
    final ok = await _guard(
      () => ref
          .read(groupAdminProvider.notifier)
          .setOnlyAdminsCanMessage(_cid, value),
    );
    if (!ok && mounted) {
      // Snap back to the stream value (G2).
      setState(() => _switchValue = previous);
    }
  }

  // ── Build ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final busy = ref.watch(groupAdminProvider);
    final convAsync = ref.watch(conversationStreamProvider(_cid));
    final membersAsync = ref.watch(groupMembersProvider(_cid));

    final convLoading =
        convAsync.isLoading && convAsync.valueOrNull == null;
    final membersLoading =
        membersAsync.isLoading && membersAsync.valueOrNull == null;

    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Group info',
        titleShown: false,
        child: convLoading || membersLoading
            ? const _GroupInfoSkeleton()
            : _buildBody(online: online, busy: busy),
      ),
    );
  }

  Widget _buildBody({
    required bool online,
    required Set<String> busy,
  }) {
    final t = context.t;
    final myId = ref.watch(currentUserIdProvider).asData?.value ?? '';
    final convAsync = ref.watch(conversationStreamProvider(_cid));
    final membersAsync = ref.watch(groupMembersProvider(_cid));
    final conv = convAsync.valueOrNull ?? widget.conversation;

    final membersError =
        membersAsync.hasError && membersAsync.valueOrNull == null;
    final members = membersAsync.valueOrNull ?? const <User>[];

    // D1: you first, then admins A→Z, then members A→Z; left never listed.
    final active = members.where((m) => m.groupRole != 'left').toList()
      ..sort((a, b) {
        int rank(User u) =>
            u.id == myId ? 0 : (u.groupRole == 'admin' ? 1 : 2);
        final byRank = rank(a).compareTo(rank(b));
        if (byRank != 0) return byRank;
        return _safeName(a.displayName)
            .toLowerCase()
            .compareTo(_safeName(b.displayName).toLowerCase());
      });

    final myMember = members.where((m) => m.id == myId).firstOrNull;
    final isLeft = myMember?.groupRole == 'left';
    // B2: an error hides every admin affordance instead of faking "member".
    final isAdmin = !membersError && myMember?.groupRole == 'admin';

    final rawName = (conv.name ?? '').trim();
    final groupName = rawName.isEmpty ? 'Group' : rawName;

    final children = <Widget>[
      const TopRoom(),
      _header(
        conv: conv,
        name: groupName,
        isAdmin: isAdmin,
        isLeft: isLeft,
        online: online,
        busy: busy,
        count: active.length,
        showCount: !membersError,
      ),
      // Under the picture, which sits between the buttons.
      OfflineNote(
        visible: !online,
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
      ),
      if (isLeft)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
          child: StatusBanner(message: "You're no longer in this group."),
        ),
      if (membersError)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
          child: StatusBanner(
            message: "Couldn't load members.",
            onRetry: () => ref.invalidate(groupMembersProvider(_cid)),
          ),
        ),
    ];

    // Signal P5 (§9): the fork notice and the chain-check warnings.
    final chainView = ref.watch(groupChainViewProvider(_cid)).valueOrNull;
    if (chainView != null && chainView.state.fork) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
        child: StatusBanner(message: kChainForkNotice),
      ));
    }
    if (chainView != null && chainView.warnings.isNotEmpty) {
      for (final e in chainView.warnings.entries) {
        final who = active.where((m) => m.id == e.key).firstOrNull;
        children.add(Padding(
          padding: const EdgeInsets.fromLTRB(12, 16, 12, 0),
          child: StatusBanner(
            key: ValueKey('chain-warning-${e.key}'),
            message: chainWarningText(_safeName(who?.displayName ?? ''), e.value),
          ),
        ));
      }
    }

    children.add(Padding(
      padding: const EdgeInsets.fromLTRB(12, 24, 12, 0),
      child: ChatInfoCards(conversation: conv, isLeft: isLeft, online: online),
    ));

    if (!membersError) {
      if (_rotatedFor case final name?) children.add(_keyRotatedCard(name));
      children.add(
        _membersSection(
          active: active,
          myId: myId,
          isAdmin: isAdmin,
          isLeft: isLeft,
          online: online,
          busy: busy,
        ),
      );
    }

    children.addAll(_invitesSection(isAdmin: isAdmin, isLeft: isLeft));
    children.addAll(_settingsSection(
      conv: conv,
      isAdmin: isAdmin,
      isLeft: isLeft,
      online: online,
      busy: busy,
    ));

    if (!online) {
      // I2: exactly ONE hint for the screen — each surface above carries
      // exactly one 38% dim of its own.
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Align(
            alignment: Alignment.centerRight,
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
      );
    }
    children.add(const SizedBox(height: 32));

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  // ── Header (C1–C3) ───────────────────────────────────────────────────

  Widget _header({
    required Conversation conv,
    required String name,
    required bool isAdmin,
    required bool isLeft,
    required bool online,
    required Set<String> busy,
    required int count,
    required bool showCount,
  }) {
    final t = context.t;
    final canEdit = isAdmin && !isLeft;
    final uploading = busy.contains('photo');
    final photoLive = canEdit && online && !uploading;

    final disc = Stack(
      alignment: Alignment.center,
      children: [
        AppAvatar(
          url: conv.iconUrl,
          initials: initialsOf(name, fallback: 'G'),
          radius: 48,
        ),
        if (uploading)
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                color: t.ink.withAlpha(115),
                shape: BoxShape.circle,
              ),
              child: const Center(child: BusySpinner()),
            ),
          ),
        if (canEdit && !uploading)
          Positioned(
            right: 2,
            bottom: 2,
            child: PhotoPickerBadge(
              onTap: photoLive ? _pickPhoto : null,
            ),
          ),
      ],
    );

    final photo = Semantics(
      container: true,
      button: canEdit,
      label: canEdit ? 'Change group photo' : null,
      excludeSemantics: true,
      onTap: photoLive ? _pickPhoto : null,
      child: GestureDetector(
        onTap: photoLive ? _pickPhoto : null,
        child: disc,
      ),
    );

    final nameStyle = TextStyle(
      fontSize: AppType.title3,
      height: 26 / AppType.title3,
      fontWeight: FontWeight.w700,
      color: t.ink,
    );
    final nameWidget = canEdit
        ? Semantics(
            container: true,
            header: true,
            button: true,
            label: 'Edit group name',
            excludeSemantics: true,
            onTap: online ? () => unawaited(_rename(name)) : null,
            child: InkWell(
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusSm),
              onTap: online ? () => unawaited(_rename(name)) : null,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          name,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: nameStyle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(AppIcons.edit, size: 18, color: t.inkSoft),
                    ],
                  ),
                ),
              ),
            ),
          )
        : Semantics(
            header: true,
            excludeSemantics: true,
            label: name,
            child: Text(
              name,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: nameStyle,
            ),
          );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Opacity(
        opacity: online || !canEdit ? 1 : .38,
        child: Column(
          children: [
            photo,
            const SizedBox(height: 16),
            nameWidget,
            if (showCount) ...[
              const SizedBox(height: 4),
              Text(
                count == 1 ? '1 member' : '$count members',
                style: TextStyle(
                  fontSize: AppType.footnote,
                  height: 18 / AppType.footnote,
                  color: t.inkSoft,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ── Members (D1–D3, E1–E2) ───────────────────────────────────────────

  Widget _keyRotatedCard(String name) {
    final t = context.t;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 0),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: t.surface2,
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        ),
        child: Row(
          children: [
            Icon(AppIcons.key, size: 24, color: t.inkSoft),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                groupKeyRotatedCopy(name),
                style: TextStyle(fontSize: AppType.subheadline, height: 22 / AppType.subheadline, color: t.ink),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _membersSection({
    required List<User> active,
    required String myId,
    required bool isAdmin,
    required bool isLeft,
    required bool online,
    required Set<String> busy,
  }) {
    final t = context.t;
    final canAdd = isAdmin && !isLeft;
    final live = online; // reads stay live; actions are gated below

    return Opacity(
      opacity: canAdd && !online ? .38 : 1,
      child: IgnorePointer(
        ignoring: canAdd && !online,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(0, canAdd ? 14 : 24, 0, 0),
              child: Row(
                children: [
                  Expanded(
                    child: SectionHeader(
                      'Members',
                      count: active.length,
                      start: 28,
                    ),
                  ),
                  // The heading has 24 above it and 8 below: 16 more above
                  // the pill puts both on one line.
                  if (canAdd)
                    Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: _addChip(onTap: live ? _openAddSheetRow : null),
                    ),
                  const SizedBox(width: 16),
                ],
              ),
            ),
            if (active.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Text(
                  'No members yet',
                  style: TextStyle(fontSize: AppType.footnote, color: t.inkSoft),
                ),
              )
            else
              // D5: drawn from the stream alone. A remove rotates the group
              // key, so nothing here ever repeats one.
              _groupCard(
                LeavingColumn<User>(
                  items: active,
                  idOf: (member) => member.id,
                  separator: const Divider(height: 1),
                  fadeIn: true,
                  itemBuilder: (context, member) => _memberRow(
                    member: member,
                    myId: myId,
                    isAdmin: isAdmin && !isLeft,
                    online: online,
                    busy: busy,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _openAddSheetRow() {
    final members =
        ref.read(groupMembersProvider(_cid)).valueOrNull ?? const <User>[];
    _openAddSheet(members);
  }

  Widget _addChip({required VoidCallback? onTap}) {
    final t = context.t;
    return Semantics(
      button: true,
      label: 'Add member',
      onTap: onTap,
      excludeSemantics: true,
      // C18: the ripple is the pill; the 48 dp area around it only taps.
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        // Min width, not fixed: "Add" is wider than 40 dp in some fonts and wrapped.
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 64, minHeight: 48),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            // D4: a small tonal button (A3), 36 dp in a 48 dp tap area.
            child: Material(
              color: t.bubbleMine,
              shape: const StadiumBorder(),
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: onTap,
                child: Container(
                  height: 36,
                  // Optically even: less room on the icon's side.
                  padding: const EdgeInsets.fromLTRB(10, 0, 14, 0),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(AppIcons.add, size: 14, color: t.ink),
                      const SizedBox(width: 4),
                      Text(
                        'Add',
                        style: TextStyle(
                          fontSize: AppType.footnote,
                          height: 18 / AppType.footnote,
                          fontWeight: FontWeight.w600,
                          color: t.ink,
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
    );
  }

  Widget _memberRow({
    required User member,
    required String myId,
    required bool isAdmin,
    required bool online,
    required Set<String> busy,
  }) {
    final t = context.t;
    final name = _safeName(member.displayName);
    final isSelf = member.id == myId;
    final isAdm = member.groupRole == 'admin';
    final key = ref.read(groupAdminProvider.notifier).memberKey(member.id);
    final rowBusy = busy.contains(key);
    final canAct = isAdmin && !isSelf && online && !rowBusy;

    final label = <String>[
      name,
      if (isAdm) 'admin',
      if (isSelf)
        'you'
      else if (member.username.trim().isNotEmpty)
        '@${member.username.trim()}',
    ].join(', ');

    // Signal P5 (D-7b): a forced key change this phone hasn't verified.
    final suspended = !isSelf &&
        (ref.watch(suspendedMembersProvider(_cid)).valueOrNull?.contains(member.id) ?? false);
    final meta = isSelf
        ? 'You'
        : suspended
        ? kSuspendedLabel
        : '@${member.username.trim()}';

    return Row(
      children: [
        Expanded(
          child: Semantics(
            container: true,
            button: canAct,
            label: label,
            hint: canAct ? 'Double tap for options' : null,
            excludeSemantics: true,
            onTap: canAct ? () => _openMemberActions(member) : null,
            child: InkWell(
              onTap: canAct ? () => _openMemberActions(member) : null,
              onLongPress: canAct ? () => _openMemberActions(member) : null,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 60),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      AppAvatar(
                        url: member.avatarUrl,
                        initials: initialsOf(name),
                        radius: 20,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: AppType.body,
                                      height: 22 / AppType.body,
                                      fontWeight: FontWeight.w600,
                                      color: t.ink,
                                    ),
                                  ),
                                ),
                                if (isAdm) ...[
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: ShapeDecoration(
                                      color: t.surface2,
                                      shape: const StadiumBorder(),
                                    ),
                                    child: Text(
                                      'Admin',
                                      style: TextStyle(
                                        fontSize: AppType.caption2,
                                        height: 14 / AppType.caption2,
                                        fontWeight: FontWeight.w600,
                                        color: t.inkSoft,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              meta,
                              // The on-hold line says what to do: at large
                              // text it wraps, never cut.
                              maxLines: suspended ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppType.subheadline,
                                height: 20 / AppType.subheadline,
                                color: t.inkSoft,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        // W12 / D-7: the whole row opens the options; no ⋮.
        if (rowBusy)
          const SizedBox(width: 48, child: Center(child: BusySpinner())),
      ],
    );
  }

  // ── Invites (F1–F2) ──────────────────────────────────────────────────

  List<Widget> _invitesSection({
    required bool isAdmin,
    required bool isLeft,
  }) {
    if (!isAdmin || isLeft) return const [];
    // F1: hidden offline (the strip already explains why).
    if (!(ref.watch(isOnlineProvider).valueOrNull ?? true)) return const [];

    final invitesAsync = ref.watch(pendingInvitesProvider(_cid));
    final rows = (invitesAsync.valueOrNull ?? const <PendingGroupInvite>[])
        .where((i) => i.status != 'accepted')
        .toList();
    final hasError = invitesAsync.hasError && invitesAsync.valueOrNull == null;

    if (rows.isEmpty && !hasError) return const [];

    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(0, 24, 0, 0),
        child: Row(
          children: [
            Expanded(child: SectionHeader(
                'Invites',
                count: rows.length,
                start: 28,
              )),
            const SizedBox(width: 16),
          ],
        ),
      ),
      if (hasError)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
          child: StatusBanner(
            message: "Couldn't load invites.",
            onRetry: () => ref.invalidate(pendingInvitesProvider(_cid)),
          ),
        ),
      if (rows.isNotEmpty)
        _groupedList([
          for (final invite in rows) _inviteRow(invite),
        ]),
    ];
  }

  Widget _inviteRow(PendingGroupInvite invite) {
    final t = context.t;
    final notifier = ref.read(groupAdminProvider.notifier);
    final pending = invite.status == 'pending';
    final key = notifier.inviteKey(
      pending ? invite.inviteId : invite.user.id,
    );
    final rowBusy = ref.watch(groupAdminProvider).contains(key);
    final name = _inviteName(invite);

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 60),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            AppAvatar(
              url: invite.user.avatarUrl,
              initials: initialsOf(name),
              radius: 20,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppType.body,
                      height: 22 / AppType.body,
                      fontWeight: FontWeight.w600,
                      color: t.ink,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    pending
                        ? (ref.watch(p5RaisedProvider) ? kInvitedLabel : 'Invite pending')
                        : invite.status == 'expired'
                        ? kInviteExpiredLabel
                        : 'Declined',
                    style: TextStyle(
                      fontSize: AppType.footnote,
                      height: 18 / AppType.footnote,
                      color: t.inkSoft,
                    ),
                  ),
                ],
              ),
            ),
            if (rowBusy)
              const SizedBox(width: 48, child: Center(child: BusySpinner()))
            else
              SizedBox(
                height: 48,
                child: AppButton(
                  variant: AppButtonVariant.text,
                  onPressed: () => unawaited(
                    pending ? _cancelInvite(invite) : _reInvite(invite),
                  ),
                  child: Text(pending ? 'Cancel' : 'Re-invite'),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _inviteName(PendingGroupInvite invite) {
    final name = invite.user.displayName.trim();
    if (name.isNotEmpty) return name;
    final handle = invite.user.username.trim();
    if (handle.isNotEmpty) return '@$handle';
    return 'Unknown';
  }

  // ── Settings (G1–G4) ─────────────────────────────────────────────────

  List<Widget> _settingsSection({
    required Conversation conv,
    required bool isAdmin,
    required bool isLeft,
    required bool online,
    required Set<String> busy,
  }) {
    final t = context.t;
    final switchBusy = busy.contains('switch');
    final switchValue = _switchValue ?? conv.onlyAdminsCanMessage;
    final children = <Widget>[];

    if (isAdmin) {
      children.add(const SectionHeader('Group settings', start: 28));
      children.add(
        _groupedList([
          Opacity(
            opacity: online ? 1 : .38,
            child: IgnorePointer(
              ignoring: !online || switchBusy,
              child: SettingsTile(
                icon: AppIcons.lock,
                title: 'Only admins can message',
                subtitle: 'Members cannot send messages',
                trailing: switchBusy
                    ? const BusySpinner()
                    : IgnorePointer(
                        child: Switch(
                          value: switchValue,
                          onChanged: (v) => unawaited(_toggleSwitch(v)),
                          activeTrackColor: t.accent,
                          inactiveTrackColor: t.surface2,
                        ),
                      ),
                onTap: switchBusy || !online
                    ? null
                    : () => unawaited(_toggleSwitch(!switchValue)),
              ),
            ),
          ),
        ]),
      );
    }

    if (!isLeft) {
      children.add(const SizedBox(height: 16));
      children.add(
        Opacity(
          opacity: online ? 1 : .38,
          child: IgnorePointer(
            ignoring: !online || _leaving,
            child: _groupedList([
              SettingsTile(
                destructive: true,
                icon: AppIcons.signOut,
                title: 'Leave group',
                trailing: _leaving ? const BusySpinner() : null,
                onTap: !online || _leaving
                    ? null
                    : () => unawaited(_confirmLeave()),
              ),
            ]),
          ),
        ),
      );
    }

    return children;
  }

  // ── Grouped list chrome (D2) ─────────────────────────────────────────

  Widget _groupedList(List<Widget> rows) => _groupCard(
    Column(
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const Divider(height: 1),
          rows[i],
        ],
      ],
    ),
  );

  Widget _groupCard(Widget child) {
    final t = context.t;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      // C18: a Material that clips, so a row's ripple shows on the card and
      // stops at its corners (R10b does the same).
      child: Material(
        color: t.surface,
        clipBehavior: Clip.antiAlias,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        child: child,
      ),
    );
  }
}

// ── Add-to-group sheet (F3–F5) ─────────────────────────────────────────

class _AddMembersSheet extends ConsumerStatefulWidget {
  const _AddMembersSheet({
    required this.conversationId,
    required this.existingMemberIds,
  });

  final String conversationId;
  final Set<String> existingMemberIds;

  @override
  ConsumerState<_AddMembersSheet> createState() => _AddMembersSheetState();
}

class _AddMembersSheetState extends ConsumerState<_AddMembersSheet> {
  final _selected = <String>{};
  final _searchController = TextEditingController();
  bool _sending = false;
  var _query = '';

  @override
  void initState() {
    super.initState();
    // F3: statuses are a best-effort enrichment; failures degrade to none.
    unawaited(_loadStatuses());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadStatuses() async {
    try {
      final statuses = await ref
          .read(groupAdminProvider.notifier)
          .inviteStatuses(widget.conversationId);
      if (mounted) _statuses = statuses;
    } catch (e) {
      debugPrint('[Group] invite status fetch failed: $e');
    }
  }

  Map<String, String> _statuses = const {};

  List<Friendship> _available(List<Friendship> friends) {
    final query = _query.trim().toLowerCase();
    return friends.where((f) {
      if (widget.existingMemberIds.contains(f.friend.id)) return false;
      if (query.isEmpty) return true;
      return f.displayName.toLowerCase().contains(query) ||
          f.friend.username.toLowerCase().contains(query);
    }).toList();
  }

  Future<void> _send(List<Friendship> available) async {
    if (_sending) return;
    final ids = available
        .where((f) => _selected.contains(f.friend.id))
        .map((f) => f.friend.id)
        .toList();
    if (ids.isEmpty) return;
    setState(() => _sending = true);
    final result = await ref
        .read(groupAdminProvider.notifier)
        .sendInvites(widget.conversationId, ids);
    if (!mounted) return;

    final message = switch ((result?.ok ?? 0, result?.failed ?? 0)) {
      (final ok, 0) when ok == 1 => 'Invite sent',
      (final ok, 0) => '$ok invites sent',
      (final ok, final failed) => '$ok sent, $failed failed. Try again.',
    };
    showToast(context, message);
    SemanticsService.sendAnnouncement(
      View.of(context),
      message,
      Directionality.of(context),
    );
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final friendsAsync = ref.watch(friendshipsProvider);
    final friends = friendsAsync.valueOrNull ?? const <Friendship>[];
    final available = _available(friends);
    final loaded = friendsAsync.valueOrNull != null;
    final selectedCount = available
        .where((f) => _selected.contains(f.friend.id))
        .length;

    return AppSheetChrome(
      key: const Key('add-members-sheet'),
      title: 'Add to group',
      titleAction: AppButton(
        busy: _sending,
        onPressed: selectedCount == 0 || _sending
            ? null
            : () => unawaited(_send(available)),
        child: Text('Invite $selectedCount'),
      ),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (friends.length > 8)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: SearchField(
                controller: _searchController,
                hint: 'Search friends',
                onChanged: (value) => setState(() => _query = value),
              ),
            ),
          Flexible(
            child: _sheetBody(friendsAsync, available, loaded),
          ),
        ],
      ),
    );
  }

  Widget _sheetBody(
    AsyncValue<List<Friendship>> friendsAsync,
    List<Friendship> available,
    bool loaded,
  ) {
    if (!loaded && friendsAsync.isLoading) {
      return SkeletonGroup(
        child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        children: [
          for (var i = 0; i < 4; i++)
            const Padding(
              padding: EdgeInsets.only(bottom: 16),
              child: Row(
                children: [
                  Skeleton(width: 40, height: 40, radius: 999),
                  SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Skeleton(width: 140, height: 14, radius: 7),
                        SizedBox(height: 8),
                        Skeleton(width: 90, height: 11, radius: 6),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
        ),
      );
    }
    if (friendsAsync.hasError && !loaded) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
        child: StatusBanner(
          message: kLoadFriendsFailedCopy,
          onRetry: () => ref.invalidate(friendshipsProvider),
        ),
      );
    }
    if (available.isEmpty) {
      // Only reached once friends have actually loaded (F3).
      return EmptyState(
        withMascot: false,
        title: "Everyone's here",
        subtitle: 'All your friends are already in this group.',
      );
    }
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        for (final friendship in available) _friendRow(friendship),
      ],
    );
  }

  Widget _friendRow(Friendship friendship) {
    final t = context.t;
    final user = friendship.friend;
    final selected = _selected.contains(user.id);
    final status = _statuses[user.id];
    final meta = status == 'pending'
        ? 'Invite pending'
        : status == 'declined'
            ? 'Declined — invite again?'
            : '@${user.username.trim()}';
    final name = _safeName(friendship.displayName);

    return Opacity(
      opacity: _sending ? .38 : 1,
      child: IgnorePointer(
        ignoring: _sending,
        child: InkWell(
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
          onTap: () => setState(() {
            if (selected) {
              _selected.remove(user.id);
            } else {
              _selected.add(user.id);
            }
          }),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Semantics(
                    container: true,
                    checked: selected,
                    label: name,
                    excludeSemantics: true,
                    child: CheckDisc(selected: selected),
                  ),
                  const SizedBox(width: 12),
                  AppAvatar(
                    url: user.avatarUrl,
                    initials: initialsOf(name),
                    radius: 20,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.body,
                            fontWeight: FontWeight.w600,
                            color: t.ink,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          meta,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.subheadline,
                            height: 20 / AppType.subheadline,
                            color: t.inkSoft,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ── Offline strip (I1) ─────────────────────────────────────────────────

// ── Loading skeleton (B1) ──────────────────────────────────────────────

class _GroupInfoSkeleton extends StatelessWidget {
  const _GroupInfoSkeleton();

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    // A7: one clock for the whole loading layout.
    return SkeletonGroup(
      child: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              children: [
                const TopRoom(),
                const Skeleton(
                  width: 96,
                  height: 96,
                  radius: 999,
                ),
                const SizedBox(height: 16),
                const Skeleton(
                  width: 150,
                  height: 18,
                  radius: 9,
                ),
                const SizedBox(height: 8),
                const Skeleton(
                  width: 80,
                  height: 12,
                  radius: 6,
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(0, 24, 0, 0),
            child: SectionHeader('Members', start: 28),
          ),
          Container(
            margin: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: t.surface,
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
              border: Border.all(color: t.line, width: 1),
            ),
            child: Column(
              children: [
                for (var i = 0; i < 3; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                    child: Row(
                      children: [
                        Skeleton(
                          width: 40,
                          height: 40,
                          radius: 999,
                        ),
                        SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Skeleton(
                                width: 140,
                                height: 14,
                                radius: 7,
                              ),
                              SizedBox(height: 8),
                              Skeleton(
                                width: 90,
                                height: 11,
                                radius: 6,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }
}

/// Edit-name dialog. It OWNS its [TextEditingController]: `showDialog`'s
/// future completes when the route pops, but the dialog subtree only
/// unmounts after the exit transition. Disposing the controller at the
/// future (the inline pattern) hit "A TextEditingController was used after
/// being disposed" on the next frame, which aborted that frame — the
/// rename failure toast never got presented. Owned here, disposal happens
/// in the dialog's own `dispose()`, after the transition.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.currentName});

  final String currentName;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.currentName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final value = _controller.text.trim();
    final canSave = value.isNotEmpty && value != widget.currentName.trim();
    return AlertDialog(
      title: const Text('Edit group name'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 50,
        onChanged: (_) => setState(() {}),
        style: TextStyle(fontSize: AppType.body, color: t.ink),
        decoration: appFieldDecoration(
          context,
          label: 'Group name',
          hint: 'Enter group name…',
        ),
      ),
      actions: [
        AppButton(
          variant: AppButtonVariant.text,
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        AppButton(
          onPressed: canSave ? () => Navigator.pop(context, value) : null,
          child: const Text('Save'),
        ),
      ],
    );
  }
}
