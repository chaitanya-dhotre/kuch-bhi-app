import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/router/app_router.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_badge.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/menu_card.dart';
import '../../../core/widgets/change_motion.dart';
import '../../../core/widgets/chat_tile.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/page_app_bar.dart';
import '../../../core/widgets/skeleton.dart';
import '../../../core/widgets/status_banner.dart';
import '../../../data/local/database/app_database.dart';
import '../../../domain/entities/conversation.dart';
import '../../../domain/entities/friendship.dart';
import '../../../features/auth/providers/auth_provider.dart';
import '../../../features/auth/providers/encryption_sync_provider.dart';
import '../../../services/identity_service.dart' show OwnIdentityStatus, kOwnPrekeysTamperedSetting;
import '../../../services/signal_providers.dart';
import '../../../services/history_backup_service.dart'
    show kHistoryPromptShown;
import '../../../features/chat/providers/message_body_provider.dart';
import '../../../features/chat/widgets/message_body_text.dart';
import '../../../features/chat/widgets/message_context_menu.dart';
import '../../../features/chat/widgets/mute_sheet.dart';
import '../../../features/friend_requests/providers/friend_request_provider.dart';
import '../../../features/mascot/capy_spots.dart';
import '../../../features/mascot/offline_bath_banner.dart';
import '../../../infrastructure/repositories/message_repository_impl.dart';
import '../message_search.dart';
import '../providers/conversations_provider.dart';
import '../providers/friends_provider.dart';
import '../widgets/home_filter_chips.dart';
import '../widgets/home_search_bar.dart';
import 'add_friend_screen.dart';

final _groupSenderNameProvider = FutureProvider.autoDispose
    .family<String?, String>((ref, senderId) async {
      if (senderId.isEmpty) return null;
      final user = await ref
          .read(appDatabaseProvider)
          .usersDao
          .getUserById(senderId);
      final name = user?.displayName.trim();
      return name == null || name.isEmpty ? null : name;
    });

/// Gives the app-bar badge a real loading boundary. The underlying count
/// provider intentionally collapses its two async sources to zero while they
/// load; keeping this value async prevents a transient zero/count swap from
/// becoming visible chrome.
final _pendingRequestCountAsyncProvider = FutureProvider<int>((ref) async {
  return ref.watch(pendingRequestCountProvider);
});

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen>
    with SingleTickerProviderStateMixin {
  late final TextEditingController _searchController;
  late final FocusNode _searchFocusNode;
  late final ScrollController _scrollController;

  // Home-chrome H-3: the "+" menu. The layer stays built until the close
  // animation ends.
  late final AnimationController _menu;
  final _plusFocus = FocusNode();
  bool _menuOpen = false;

  String _query = '';

  // Widget sweep D-1: the list filter, and the Messages results for the
  // current query (ids only; the text is read again when a row builds).
  HomeFilter _filter = HomeFilter.all;
  List<MessageSearchHit> _messageHits = const [];
  bool _messageSearchPending = false;
  int _messageSearchGen = 0;
  Timer? _messageSearchDebounce;
  bool _backupBannerVisible = false;
  bool _backupBannerDismissed = false;
  bool _identityPromptOpen = false;
  bool _upgradeBannerDismissed = false;
  String? _openingFriendId;
  double? _searchOriginOffset;

  // Motion D2: the last chat order, and each id's slot before a reorder.
  List<String> _order = const [];
  Map<String, int> _prevSlot = const {};
  int _reorderGen = 0;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _searchFocusNode = FocusNode();
    _scrollController = ScrollController();
    _menu = AnimationController(vsync: this)
      ..addStatusListener((s) {
        if (s == AnimationStatus.dismissed && mounted) setState(() {});
      });
  }

  @override
  void dispose() {
    _messageSearchDebounce?.cancel();
    _messageSearchGen++;
    _searchController.dispose();
    _searchFocusNode.dispose();
    _scrollController.dispose();
    _menu.dispose();
    _plusFocus.dispose();
    super.dispose();
  }

  void _openMenu() {
    // Reduced motion: a plain 150 ms fade (L7), no scale or stagger.
    _menu
      ..duration = MediaQuery.disableAnimationsOf(context)
          ? WarmPopTokens.motionFast
          : WarmPopTokens.motionBase
      ..reverseDuration = WarmPopTokens.motionFast;
    setState(() => _menuOpen = true);
    _menu.forward();
  }

  /// [refocus] is false after a row pick: the next screen takes focus.
  void _closeMenu({bool refocus = true}) {
    if (!_menuOpen) return;
    setState(() => _menuOpen = false);
    _menu.reverse();
    if (refocus) _plusFocus.requestFocus();
  }

  void _handleSearchChanged(String value) {
    final oldQuery = _query.trim();
    final nextQuery = value.trim();
    if (oldQuery.isEmpty && nextQuery.isNotEmpty) {
      _searchOriginOffset = _scrollController.hasClients
          ? _scrollController.offset
          : null;
    }
    if (value == _query) return;
    setState(() => _query = value);
    if (nextQuery != oldQuery) _scheduleMessageSearch(nextQuery);
    if (oldQuery.isNotEmpty && nextQuery.isEmpty) {
      _restoreSearchScroll();
    }
  }

  /// D-1 Messages: 250 ms after the last keystroke, decrypt-on-query over
  /// this phone's messages ([HomeMessageSearch]). A newer keystroke cancels
  /// an older search between chunks; only the newest answer lands.
  void _scheduleMessageSearch(String query) {
    _messageSearchDebounce?.cancel();
    final gen = ++_messageSearchGen;
    if (query.isEmpty) {
      setState(() {
        _messageHits = const [];
        _messageSearchPending = false;
      });
      return;
    }
    setState(() => _messageSearchPending = true);
    _messageSearchDebounce = Timer(
      const Duration(milliseconds: 250), // motion-allow: input debounce
      () async {
        List<MessageSearchHit> hits;
        try {
          hits = await ref
              .read(homeMessageSearchProvider)
              .search(query, isCancelled: () => gen != _messageSearchGen);
        } catch (_) {
          hits = const [];
        }
        if (!mounted || gen != _messageSearchGen) return;
        setState(() {
          _messageHits = hits;
          _messageSearchPending = false;
        });
      },
    );
  }

  void _setFilter(HomeFilter filter) {
    if (filter == _filter) return;
    setState(() => _filter = filter);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  // Room under the last row for the floating search bar.
  double get _listBottom => 88 + MediaQuery.paddingOf(context).bottom;

  bool _passesFilter(Conversation c) => switch (_filter) {
    HomeFilter.all => true,
    HomeFilter.unread => c.unreadCount > 0,
    HomeFilter.groups => c.isGroup,
  };

  void _openMessageHit(Conversation conv, MessageSearchHit hit) {
    ref.read(pendingChatJumpProvider.notifier).state = (
      conversationId: conv.id,
      localId: hit.localId,
    );
    context.push(AppRoutes.chat, extra: conv);
  }

  void _restoreSearchScroll() {
    final origin = _searchOriginOffset;
    _searchOriginOffset = null;
    if (origin == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      final max = _scrollController.position.maxScrollExtent;
      _scrollController.jumpTo(origin.clamp(0.0, max).toDouble());
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final authState = ref.watch(authProvider).valueOrNull;
    final user = authState is AuthAuthenticated ? authState.user : null;
    final pendingCount =
        ref.watch(_pendingRequestCountAsyncProvider).valueOrNull ?? 0;
    final conversationsAsync = ref.watch(conversationsProvider);
    final friendsAsync = ref.watch(friendshipsProvider);
    final backupAsync = ref.watch(showBackupBannerProvider);

    // Keep an already-visible banner through a provider refresh. Initial
    // loading remains hidden until the provider has produced its first value.
    ref.listen<AsyncValue<bool>>(showBackupBannerProvider, (_, next) {
      final value = next.valueOrNull;
      if (value == null || !mounted) return;
      if (value) {
        if (!_backupBannerDismissed && !_backupBannerVisible) {
          setState(() => _backupBannerVisible = true);
        }
      } else if (_backupBannerVisible || _backupBannerDismissed) {
        setState(() {
          _backupBannerVisible = false;
          _backupBannerDismissed = false;
        });
      }
    });
    if (backupAsync.valueOrNull == true &&
        !_backupBannerVisible &&
        !_backupBannerDismissed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _backupBannerVisible || _backupBannerDismissed) return;
        setState(() => _backupBannerVisible = true);
      });
    }
    final showBackupBanner =
        !_backupBannerDismissed &&
        (backupAsync.hasValue
            ? backupAsync.valueOrNull == true
            : _backupBannerVisible);
    // B4 / D9: one banner at a time, no backup wins.
    final showUpgradeBanner =
        !showBackupBanner &&
        !_upgradeBannerDismissed &&
        ref.watch(showBackupUpgradeBannerProvider).valueOrNull == true;
    // Signal P3 (§10): the recovery-key prompt opens once after the update;
    // after "Later" a lasting banner leads back to it.
    ref.listen<AsyncValue<HistoryBackupHome>>(historyBackupHomeProvider,
        (_, next) {
      if (next.valueOrNull != HistoryBackupHome.prompt || !mounted) return;
      unawaited(_openHistoryPrompt());
    });
    // Signal P4 (§10): switch day waits for the recovery key, with no
    // "Later"; §8: the owner's own key needs the operator, or someone with
    // this login changed the prekeys.
    final idStatus = ref.watch(ownIdentityStatusProvider).value;
    ref.listen(ownIdentityStatusProvider, (_, next) {
      if (next.value == OwnIdentityStatus.needsRecoveryKey && mounted &&
          !_identityPromptOpen) {
        _identityPromptOpen = true;
        unawaited(context.push(AppRoutes.identityPrompt).whenComplete(
          () => _identityPromptOpen = false,
        ));
      }
    });
    final unlockDigits = ref.watch(ownUnlockDigitsProvider).valueOrNull;
    final identityNotice = switch (idStatus) {
      OwnIdentityStatus.needsOperator =>
        operatorNoticeText(kOwnKeyMismatch, unlockDigits),
      OwnIdentityStatus.needsRestore => kRestoreWithRecoveryKey,
      OwnIdentityStatus.waitingForUnlock =>
        operatorNoticeText(kAskOperatorNewKey, unlockDigits),
      _ => ref.watch(ownPrekeysTamperedProvider).valueOrNull == true
          ? kOwnPrekeysTampered
          : null,
    };
    final showHistoryPaused = !showBackupBanner &&
        !showUpgradeBanner &&
        ref.watch(historyBackupHomeProvider).valueOrNull ==
            HistoryBackupHome.paused;

    final list = RefreshIndicator(
      color: t.accent,
      onRefresh: _refreshHome,
      child: conversationsAsync.when(
        loading: _buildLoadingSkeleton,
        error: (error, stackTrace) => _buildErrorState(),
        data: (allConversations) {
          final hasRenderableConversations = allConversations.any(
            (conversation) =>
                conversation.type != 'direct' || conversation.otherUser != null,
          );
          if (friendsAsync.isLoading && !hasRenderableConversations) {
            return _buildLoadingSkeleton();
          }
          return _buildList(
            allConversations,
            friendsAsync.valueOrNull ?? const [],
            friendsHasError: friendsAsync.hasError,
          );
        },
      ),
    );
    final searchBar = HomeSearchBar(
      controller: _searchController,
      focusNode: _searchFocusNode,
      onChanged: _handleSearchChanged,
      onClear: _restoreSearchScroll,
    );
    // Bar and menu share this inset so the card lines up with the "+".
    Widget barSlot(Widget child, {Key? key}) => Positioned(
      key: key,
      right: 12,
      bottom: 0,
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.only(bottom: 12),
        child: child,
      ),
    );
    final scaffold = Scaffold(
      appBar: AppBar(
        backgroundColor: t.bg,
        surfaceTintColor: t.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(AppConstants.appName, style: pageTitleStyle(context)),
        actions: [
          _RequestsButton(
            count: pendingCount,
            onPressed: () => context.push(AppRoutes.friendRequests),
          ),
          _ProfileButton(
            url: user?.avatarUrl,
            initials: initialsOf(user?.displayName ?? 'K'),
            onPressed: () => context.push(AppRoutes.profile),
          ),
        ],
      ),
      body: Column(
        children: [
          if (identityNotice != null)
            Padding(
              key: const ValueKey('home-identity-notice'),
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: _BackupBanner(
                copy: identityNotice,
                icon: Icons.shield_outlined,
                onTap: idStatus == OwnIdentityStatus.needsRestore
                    ? () => unawaited(context.push(AppRoutes.identityRestore))
                    : () {},
                // Only the prekey warning closes (author 2026-12-16): the
                // other two last until the operator fixes the key.
                onDismiss: identityNotice == kOwnPrekeysTampered
                    ? _dismissPrekeysWarning
                    : null,
                dismissLabel: 'Dismiss warning',
              ),
            ),
          _BackupBannerSlot(
            upgrade: showUpgradeBanner,
            paused: showHistoryPaused,
            visible: showBackupBanner || showUpgradeBanner || showHistoryPaused,
            onTap: () => context.push(
              showHistoryPaused
                  ? AppRoutes.historyPrompt
                  : showUpgradeBanner
                  ? AppRoutes.backupPinChange
                  : AppRoutes.backupPinSetup,
            ),
            onDismiss: showUpgradeBanner
                ? _dismissUpgradeBanner
                : _dismissBackupBanner,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: HomeFilterChips(value: _filter, onChanged: _setFilter),
          ),
          OfflineBathBanner(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            tapToRetry: true,
            onRetry: () => unawaited(_refreshHome()),
          ),
          // Widget sweep D-1 (user pick 2026-11-22, Raycast look): search
          // and new chat float over the list's end. In the body (not
          // bottomNavigationBar) so the bar rides up with the keyboard.
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(child: list),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 112,
                  // The list fades out under the bar; taps pass through.
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          // Fades over the top half, solid behind the bar.
                          colors: [t.bg.withAlpha(0), t.bg],
                          stops: const [0, .5],
                        ),
                      ),
                    ),
                  ),
                ),
                // 12 dp in, the same edge as the chat cards and chips.
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 0,
                  child: SafeArea(
                    top: false,
                    minimum: const EdgeInsets.only(bottom: 12),
                    child: Row(
                      children: [
                        Expanded(child: searchBar),
                        // The "+" is drawn above the scrim, below.
                        const SizedBox(width: 12 + kHomeBarHeight),
                      ],
                    ),
                  ),
                ),
                // H-3: scrim over the list and the pill, card above it.
                if (!_menu.isDismissed) ...[
                  Positioned.fill(
                    child: IgnorePointer(
                      ignoring: !_menuOpen,
                      child: BlockSemantics(
                        child: ExcludeSemantics(
                          child: GestureDetector(
                            key: const ValueKey('home-menu-scrim'),
                            behavior: HitTestBehavior.opaque,
                            onTap: _closeMenu,
                            child: FadeTransition(
                              opacity: _menu,
                              child: const ColoredBox(
                                color: WarmPopTokens.scrim,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  barSlot(
                    Padding(
                      padding: const EdgeInsets.only(
                        bottom: kHomeBarHeight + 12,
                      ),
                      child: IgnorePointer(
                        ignoring: !_menuOpen,
                        child: _NewChatMenu(
                          animation: _menu,
                          onAddFriend: () {
                            _closeMenu(refocus: false);
                            showAddFriendSheet(context, ref);
                          },
                          onNewGroup: () {
                            _closeMenu(refocus: false);
                            context.push(AppRoutes.createGroup);
                          },
                        ),
                      ),
                    ),
                  ),
                ],
                barSlot(
                  _NewChatButton(
                    open: _menuOpen,
                    focusNode: _plusFocus,
                    onPressed: _menuOpen ? _closeMenu : _openMenu,
                  ),
                  // Keyed: the menu layer is inserted before it on open, and
                  // an unkeyed slot would remount the "+" mid-turn (no turn).
                  key: const ValueKey('home-new-chat-slot'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return PopScope(
      canPop: !_menuOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeMenu();
      },
      child: scaffold,
    );
  }

  Future<void> _openHistoryPrompt() async {
    final db = ref.read(appDatabaseProvider);
    if (await db.settingsDao.getSetting(kHistoryPromptShown) != null) return;
    await db.settingsDao.setSetting(kHistoryPromptShown, 'true');
    if (!mounted) return;
    await context.push(AppRoutes.historyPrompt);
    if (mounted) ref.invalidate(historyBackupHomeProvider);
  }

  Future<void> _dismissPrekeysWarning() async {
    await ref
        .read(appDatabaseProvider)
        .settingsDao
        .deleteSetting(kOwnPrekeysTamperedSetting);
    ref.invalidate(ownPrekeysTamperedProvider);
  }

  Future<void> _dismissBackupBanner() async {
    if (mounted) {
      setState(() {
        _backupBannerDismissed = true;
        _backupBannerVisible = false;
      });
    }
    final db = ref.read(appDatabaseProvider);
    await db.settingsDao.setSetting(
      'backup_reminder_dismissed_at',
      DateTime.now().toIso8601String(),
    );
    ref.invalidate(showBackupBannerProvider);
  }

  Future<void> _dismissUpgradeBanner() async {
    setState(() => _upgradeBannerDismissed = true);
    await ref
        .read(appDatabaseProvider)
        .settingsDao
        .setSetting(
          'backup_upgrade_dismissed_at',
          DateTime.now().toIso8601String(),
        );
    ref.invalidate(showBackupUpgradeBannerProvider);
  }

  Future<void> _refreshHome() async {
    ref.invalidate(conversationsProvider);
    ref.invalidate(friendshipsProvider);
    try {
      await Future.wait<void>([
        ref.read(conversationsProvider.future).then<void>((_) {}),
        ref.read(friendshipsProvider.future).then<void>((_) {}),
      ]);
    } catch (_) {
      // RefreshIndicator should finish quietly; the provider error branch is
      // the durable recovery surface.
    }
  }

  Widget _buildLoadingSkeleton() {
    // A7: one group, one breath for every placeholder on Home.
    return SkeletonGroup(
      child: ListView(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 88),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(4, 12, 4, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Skeleton(width: 56, height: 12, radius: 6),
            ),
          ),
          for (var index = 0; index < 4; index++)
            _HomeSkeletonTile(index: index),
        ],
      ),
    );
  }

  Widget _buildErrorState() {
    return ListView(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: _listBottom),
      children: [
        SizedBox(
          height: MediaQuery.sizeOf(context).height * .58,
          child: EmptyState(
            mascot: capySpot('X3').build(),
            title: 'Couldn’t load your chats',
            subtitle: kConnectionRetryCopy,
            action: FilledButton(
              onPressed: () => unawaited(_refreshHome()),
              child: const Text('Retry'),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildList(
    List<Conversation> allConversations,
    List<Friendship> friendships, {
    required bool friendsHasError,
  }) {
    // Unsynced direct conversations are intentionally excluded from Chats.
    // The matching friend remains in Friends until its peer row is available.
    final conversations = allConversations
        .where(
          (conversation) =>
              !(conversation.type == 'direct' &&
                  conversation.otherUser == null),
        )
        .toList();
    final conversationUserIds = conversations
        .where(
          (conversation) =>
              conversation.type == 'direct' && conversation.otherUser != null,
        )
        .map((conversation) => conversation.otherUser!.id)
        .toSet();
    final friends = friendships
        .where(
          (friendship) => !conversationUserIds.contains(friendship.friend.id),
        )
        .toList();

    final query = _query.trim().toLowerCase();
    // D-1: the chips narrow chats; friends without a chat show under All only.
    final shownConversations = conversations.where(_passesFilter).toList();
    final shownFriends = _filter == HomeFilter.all
        ? friends
        : const <Friendship>[];
    final filteredConversations = _filterByName(shownConversations, query);
    final filteredFriends = _filterByName(shownFriends, query);

    if (query.isEmpty && conversations.isEmpty && friends.isEmpty) {
      return _buildEmptyList();
    }

    // D-1 Messages: hits whose chat is on the list (and passes the chip).
    final convById = {for (final c in shownConversations) c.id: c};
    final messageHits = query.isEmpty
        ? const <(Conversation, MessageSearchHit)>[]
        : [
            for (final h in _messageHits)
              if (convById[h.conversationId] case final c?) (c, h),
          ];

    if (query.isNotEmpty &&
        filteredConversations.isEmpty &&
        filteredFriends.isEmpty &&
        messageHits.isEmpty &&
        !_messageSearchPending) {
      return _buildNoResultsList(
        'No chats, friends or messages match ‘${_query.trim()}’.',
      );
    }

    // D2: a new order (not a search filter) slides the rows on screen.
    final ids = [for (final c in filteredConversations) c.id];
    if (!listEquals(ids, _order)) {
      if (query.isEmpty && _order.isNotEmpty) {
        _prevSlot = {for (var i = 0; i < _order.length; i++) _order[i]: i};
        _reorderGen++;
        // Only this frame's rows read it: one scrolled in later never fades.
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => _prevSlot = const {},
        );
      } else {
        _prevSlot = const {};
      }
      _order = ids;
    }

    final children = <Widget>[];
    final searching = query.isNotEmpty;
    final peopleCount = filteredConversations.length + filteredFriends.length;
    if (searching && peopleCount > 0) {
      children.add(
        _HomeSectionHeader(
          key: const ValueKey('home-section-people'),
          title: 'People',
          count: peopleCount,
        ),
      );
    }
    if (filteredConversations.isNotEmpty) {
      if (!searching) {
        children.add(
          _HomeSectionHeader(
            key: const ValueKey('home-section-chats'),
            title: 'Chats',
            count: filteredConversations.length,
          ),
        );
      }
      children.addAll(
        filteredConversations.indexed.map(
          (e) => ReorderSlide(
            key: ValueKey('conversation-${e.$2.id}'),
            slot: e.$1,
            previousSlot: _prevSlot[e.$2.id],
            generation: _reorderGen,
            child: _ConversationTile(conv: e.$2),
          ),
        ),
      );
    } else if (!searching && _filter != HomeFilter.all) {
      children.add(
        Padding(
          key: const ValueKey('home-filter-empty'),
          padding: const EdgeInsets.only(top: 24),
          child: _NoResultsLine(
            _filter == HomeFilter.unread
                ? 'No unread chats.'
                : 'No group chats yet.',
          ),
        ),
      );
    }

    if (friendsHasError && filteredFriends.isNotEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: StatusBanner(
            message: 'Couldn’t load your friends.',
            onRetry: () => unawaited(_refreshHome()),
          ),
        ),
      );
    }

    if (filteredFriends.isNotEmpty) {
      if (!searching) {
        children.add(
          _HomeSectionHeader(
            key: const ValueKey('home-section-friends'),
            title: 'Friends',
            count: filteredFriends.length,
          ),
        );
      }
      children.addAll(
        filteredFriends.map(
          (friendship) => _FriendsTile(
            key: ValueKey('friend-${friendship.friend.id}'),
            entity: friendship,
            opening: _openingFriendId == friendship.friend.id,
            onTap: () => _openChat(friendship.friend.id),
          ),
        ),
      );
    }

    if (searching && (messageHits.isNotEmpty || _messageSearchPending)) {
      children.add(
        _HomeSectionHeader(
          key: const ValueKey('home-section-messages'),
          title: 'Messages',
          count: messageHits.length,
        ),
      );
      if (messageHits.isEmpty) {
        children.add(
          const _NoResultsLine(
            'Searching messages…',
            key: ValueKey('home-messages-searching'),
          ),
        );
      }
      // One card per chat, chats in order of their newest hit.
      final byChat = <String, (Conversation, List<MessageSearchHit>)>{};
      for (final (c, h) in messageHits) {
        (byChat[c.id] ??= (c, <MessageSearchHit>[])).$2.add(h);
      }
      children.addAll(
        byChat.values.map(
          (g) => _MessageHitGroup(
            key: ValueKey('message-hits-${g.$1.id}'),
            conversation: g.$1,
            hits: g.$2,
            query: _query.trim(),
            onOpen: (hit) => _openMessageHit(g.$1, hit),
          ),
        ),
      );
    }

    return ListView.builder(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.only(bottom: _listBottom),
      itemCount: children.length,
      itemBuilder: (_, index) => children[index],
      // D2: a moved row keeps its element, so it can slide from its old slot.
      findChildIndexCallback: (key) {
        final i = children.indexWhere((w) => w.key == key);
        return i < 0 ? null : i;
      },
    );
  }

  List<T> _filterByName<T>(List<T> values, String query) {
    if (query.isEmpty) return List<T>.of(values);
    return values.where((value) {
      final name = value is Conversation
          ? value.displayName
          : (value as Friendship).displayName;
      return name.toLowerCase().contains(query);
    }).toList();
  }

  Widget _buildEmptyList() {
    return ListView(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: _listBottom),
      children: [
        SizedBox(
          height: MediaQuery.sizeOf(context).height * .58,
          child: EmptyState(
            mascot: capySpot('X2').build(),
            title: 'No chats yet',
            subtitle: 'Add friends to start chatting.',
            action: FilledButton.icon(
              onPressed: () => showAddFriendSheet(context, ref),
              icon: const Icon(Icons.person_add_outlined),
              label: const Text(kAddFriendCtaLabel),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildNoResultsList(String message) {
    return ListView(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: _listBottom),
      children: [
        SizedBox(
          height: MediaQuery.sizeOf(context).height * .45,
          child: Center(child: _NoResultsLine(message)),
        ),
      ],
    );
  }

  Future<void> _openChat(String otherUserId) async {
    if (_openingFriendId != null) return;
    setState(() => _openingFriendId = otherUserId);
    try {
      // Only the wait is bounded: a slow sync keeps running and lands in
      // Drift, so the next tap finds the chat locally.
      final conversation = await ref
          .read(messageRepositoryProvider)
          .getOrCreateDirectConversation(otherUserId)
          .timeout(const Duration(seconds: 8));
      if (mounted) {
        context.push(AppRoutes.chat, extra: conversation);
      }
    } catch (_) {
      if (!mounted) return;
      showToast(
        context,
        'Chat is not ready yet. Try again in a moment.',
        error: true,
      );
    } finally {
      if (mounted) setState(() => _openingFriendId = null);
    }
  }
}

class _RequestsButton extends StatelessWidget {
  const _RequestsButton({required this.count, required this.onPressed});

  final int count;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final label = count > 0
        ? '$count pending requests'
        : kNoPendingRequestsCopy;
    return Semantics(
      button: true,
      label: label,
      child: SizedBox(
        width: 48,
        height: 48,
        child: IconButton(
          onPressed: onPressed,
          tooltip: 'Friend requests',
          icon: Stack(
            clipBehavior: Clip.none,
            children: [
              const Icon(Icons.person_add_alt_1_outlined),
              Positioned(
                top: -7,
                right: -8,
                // B6: a new request pops the count on springSoft.
                child: PopOnChange(
                  value: count,
                  child: AppBadge(count: count),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ProfileButton extends StatefulWidget {
  const _ProfileButton({
    this.url,
    required this.initials,
    required this.onPressed,
  });

  final String? url;
  final String initials;
  final VoidCallback onPressed;

  @override
  State<_ProfileButton> createState() => _ProfileButtonState();
}

class _ProfileButtonState extends State<_ProfileButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Semantics(
      button: true,
      label: 'Your profile',
      child: SizedBox(
        width: 56,
        height: 48,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: widget.onPressed,
            onHighlightChanged: (value) => setState(() => _pressed = value),
            child: Center(
              child: AnimatedContainer(
                duration: motionOf(context, WarmPopTokens.motionFast),
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: _pressed ? t.line : t.bg,
                    width: _pressed ? 1.5 : 0,
                  ),
                ),
                child: AppAvatar(
                  url: widget.url,
                  initials: widget.initials,
                  radius: 18,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BackupBannerSlot extends StatelessWidget {
  const _BackupBannerSlot({
    required this.upgrade,
    this.paused = false,
    required this.visible,
    required this.onTap,
    required this.onDismiss,
  });

  final bool upgrade;
  final bool paused;
  final bool visible;
  final VoidCallback onTap;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: motionOf(context, WarmPopTokens.motionBase),
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: Alignment.topCenter,
        children: [...previousChildren, if (currentChild != null) currentChild],
      ),
      child: visible
          ? Padding(
              key: ValueKey(
                paused
                    ? 'home-history-paused-banner'
                    : upgrade
                    ? 'home-upgrade-banner'
                    : 'home-backup-banner',
              ),
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: paused
                  ? _BackupBanner(
                      copy: _BackupBanner.pausedCopy,
                      icon: Icons.cloud_off_rounded,
                      onTap: onTap,
                    )
                  : upgrade
                  ? _BackupBanner(
                      copy: _BackupBanner.upgradeCopy,
                      dismissLabel: 'Dismiss reminder',
                      onTap: onTap,
                      onDismiss: onDismiss,
                    )
                  : _BackupBanner(onTap: onTap, onDismiss: onDismiss),
            )
          : const SizedBox.shrink(key: ValueKey('home-no-backup-banner')),
    );
  }
}

class _BackupBanner extends StatelessWidget {
  const _BackupBanner({
    required this.onTap,
    this.onDismiss,
    this.copy = setupCopy,
    this.icon = Icons.warning_amber_rounded,
    this.dismissLabel = 'Dismiss backup reminder',
  });

  final VoidCallback onTap;

  /// Null for the lasting "paused" banner: it has no close button.
  final VoidCallback? onDismiss;
  final IconData icon;
  final String copy;
  final String dismissLabel;

  static const setupCopy =
      'Back up your encryption key so you can restore your messages after a reinstall. Tap to set up.';
  static const pausedCopy = kHistoryBackupPaused;
  static const upgradeCopy =
      "Your backup uses a short PIN that's easy to crack. Tap to get a recovery key.";

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Semantics(
      container: true,
      label: copy,
      child: Material(
        color: t.accentSoft,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
            child: Row(
              children: [
                Icon(icon, color: t.accentText),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    copy,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (onDismiss != null)
                  Semantics(
                    button: true,
                    label: dismissLabel,
                    child: IconButton(
                      onPressed: onDismiss,
                      tooltip: dismissLabel,
                      icon: Icon(Icons.close, color: t.inkSoft, size: 20),
                    ),
                  )
                else
                  const SizedBox(height: 48),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HomeSectionHeader extends StatelessWidget {
  const _HomeSectionHeader({
    super.key,
    required this.title,
    required this.count,
  });

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              height: 1.27,
              letterSpacing: .1,
              color: t.inkFaint,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
            decoration: BoxDecoration(
              color: t.surface2,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              '$count',
              style: TextStyle(
                fontSize: 11,
                height: 14 / 11,
                fontWeight: FontWeight.w600,
                color: t.inkSoft,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _NoResultsLine extends StatelessWidget {
  const _NoResultsLine(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 13,
          height: 18 / 13,
          color: context.t.inkFaint,
        ),
      ),
    );
  }
}

class _HomeSkeletonTile extends StatelessWidget {
  const _HomeSkeletonTile({required this.index});

  final int index;

  @override
  Widget build(BuildContext context) {
    final nameWidths = const [88.0, 118.0, 70.0, 102.0];
    final previewWidths = const [158.0, 120.0, 136.0, 104.0];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: context.t.surface,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              const Skeleton(height: 40, width: 40, radius: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Skeleton(height: 12, width: nameWidths[index], radius: 6),
                    const SizedBox(height: 8),
                    Skeleton(
                      height: 10,
                      width: previewWidths[index],
                      radius: 5,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The new-chat button beside the search pill: same height, surface and
/// shadow as the pill (Raycast look, user pick 2026-11-22).
class _NewChatButton extends StatelessWidget {
  const _NewChatButton({
    required this.open,
    required this.focusNode,
    required this.onPressed,
  });

  final bool open;
  final FocusNode focusNode;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    // H-3: never moves; its "+" turns 45° into the menu's "×".
    final button = MergeSemantics(
      child: Semantics(
        expanded: open,
        child: IconButton(
          focusNode: focusNode,
          onPressed: onPressed,
          tooltip: open ? 'Close menu' : 'New chat',
          color: t.ink,
          icon: AnimatedRotation(
            turns: open ? 1 / 8 : 0,
            // User 2026-11-22: 150 ms ease-out read as a jump; ease-in-out
            // over the card's open time turns evenly, both ways.
            duration: motionOf(context, WarmPopTokens.motionBase),
            curve: WarmPopTokens.curveMove,
            child: const Icon(Icons.add, size: 24),
          ),
        ),
      ),
    );
    return Container(
      key: const ValueKey('home-new-chat-button'),
      width: kHomeBarHeight,
      height: kHomeBarHeight,
      decoration: BoxDecoration(
        color: t.surface,
        shape: BoxShape.circle,
        border: Border.all(color: t.line),
        boxShadow: WarmPopTokens.cardShadow(t.shadow),
      ),
      child: button,
    );
  }
}

/// H-3: the "+" menu card. Opens like the long-press menu (C6): scale
/// 0.95 → 1 from its bottom-right corner with a fade, rows 30 ms apart;
/// closes in [WarmPopTokens.motionFast] with no stagger.
class _NewChatMenu extends StatelessWidget {
  const _NewChatMenu({
    required this.animation,
    required this.onAddFriend,
    required this.onNewGroup,
  });

  final AnimationController animation;
  final VoidCallback onAddFriend;
  final VoidCallback onNewGroup;

  @override
  Widget build(BuildContext context) {
    return MenuCard(
      cardKey: const ValueKey('home-new-chat-menu'),
      animation: animation,
      origin: Alignment.bottomRight,
      children: [
        SheetActionRow(
          autofocus: true,
          icon: Icons.person_add_outlined,
          label: 'Add a friend',
          onTap: onAddFriend,
        ),
        SheetActionRow(
          icon: Icons.group_add_outlined,
          label: 'New group',
          onTap: onNewGroup,
        ),
      ],
    );
  }
}

class _FriendsTile extends StatelessWidget {
  const _FriendsTile({
    super.key,
    required this.entity,
    required this.onTap,
    this.opening = false,
  });

  final Friendship entity;
  final VoidCallback onTap;

  /// The chat is being fetched: the tile says so and ignores taps.
  final bool opening;

  @override
  Widget build(BuildContext context) {
    final friend = entity.friend;
    final online = friend.isOnline;
    final subtitle = opening
        ? 'Opening chat…'
        : online
        ? 'Online'
        : 'Tap to start chatting';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: ChatTile(
        key: ValueKey('chat-tile-friend-${friend.id}'),
        title: entity.displayName,
        subtitle: subtitle,
        subtitleColor: online && !opening
            ? _accessibleOnlineTextColor(context)
            : null,
        avatarUrl: friend.avatarUrl,
        isOnline: online,
        semanticSubtitle: subtitle,
        onTap: opening ? null : onTap,
      ),
    );
  }
}

class _ConversationTile extends ConsumerWidget {
  const _ConversationTile({required this.conv});

  final Conversation conv;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // P7 (spec §3): no stored preview string exists anymore — the tile's
    // subtitle is DERIVED (newest row via messageBodyProvider; media/system
    // labels are constants; empty conversation → this fallback). Never a
    // durable plaintext fallback.
    // #74: pointer-DOWN (not tap) kicks the predecrypt — the ~250ms open
    // transition then hides the decrypt work. Listener, NOT GestureDetector
    // onTapDown: a parent tap recognizer never WINS the arena (the tile's
    // own tap does), so its onTapDown would never fire. Raw pointer events
    // dispatch regardless of the arena. A failed/aborted press just warms
    // cache early; the method swallows its own errors.
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Listener(
        onPointerDown: (_) {
          debugPrint('[Msg] TAPDOWN fired conv=${conv.id}');
          unawaited(
            ref.read(messageRepositoryProvider).predecryptConversation(conv.id),
          );
        },
        child: _ConversationTileContent(conv: conv),
      ),
    );
  }
}

class _ConversationTileContent extends ConsumerWidget {
  const _ConversationTileContent({required this.conv});

  final Conversation conv;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    const fallback = 'Tap to open chat';
    final authState = ref.watch(authProvider).valueOrNull;
    final currentUserId = authState is AuthAuthenticated
        ? authState.user.id
        : null;
    final unread = conv.unreadCount > 0;
    final previewStyle = TextStyle(
      fontSize: 13,
      fontWeight: unread ? FontWeight.w600 : FontWeight.w400,
      color: unread ? context.t.ink : context.t.inkSoft,
    );
    final preview = conv.isGroup
        ? _GroupConversationPreview(
            conversation: conv,
            currentUserId: currentUserId,
            fallback: fallback,
            style: previewStyle,
          )
        : ConversationPreviewText(
            conversation: conv,
            fallback: fallback,
            style: previewStyle,
          );

    return ChatTile(
      key: ValueKey('chat-tile-conversation-${conv.id}'),
      title: conv.displayName,
      subtitle: fallback,
      subtitleWidget: preview,
      semanticSubtitle: fallback,
      time: conv.lastMessageAt != null
          ? chatTileTime(conv.lastMessageAt!)
          : null,
      unreadCount: conv.unreadCount,
      avatarUrl: conv.isGroup ? conv.iconUrl : conv.avatarUrl,
      isGroup: conv.isGroup,
      isPinned: conv.isPinned,
      isMuted: conv.isMuted,
      isOnline: conv.isGroup ? null : conv.otherUser?.isOnline,
      heroId: conv.id,
      flashKey: conv.lastMessageAt,
      onTap: () => context.push(AppRoutes.chat, extra: conv),
      onLongPress: () => _showConversationMenu(context, ref),
      // D-2: right = read / unread, left = pin / unpin. Same handlers (and
      // toasts) as the long-press sheet, which stays.
      swipeRight: unread
          ? ChatTileSwipeAction(
              icon: Icons.mark_chat_read_outlined,
              label: 'Read',
              semanticsLabel: 'Mark as read',
              onTrigger: () => unawaited(_markRead(context, ref)),
            )
          : ChatTileSwipeAction(
              icon: Icons.mark_chat_unread_outlined,
              label: 'Unread',
              semanticsLabel: 'Mark as unread',
              onTrigger: () => unawaited(_markUnread(context, ref)),
            ),
      swipeLeft: ChatTileSwipeAction(
        icon: conv.isPinned ? Icons.push_pin_outlined : Icons.push_pin,
        label: conv.isPinned ? 'Unpin' : 'Pin',
        semanticsLabel: conv.isPinned
            ? 'Unpin conversation'
            : 'Pin conversation',
        onTrigger: () => unawaited(_togglePinned(context, ref)),
      ),
    );
  }

  void _showConversationMenu(BuildContext context, WidgetRef ref) {
    const fallback = 'Tap to open chat';
    final actions = <ConversationMenuAction>[
      ConversationMenuAction(
        label: 'Pin conversation',
        icon: conv.isPinned ? Icons.push_pin : Icons.push_pin_outlined,
        trailing: conv.isPinned ? 'On' : 'Off',
        semanticsLabel: conv.isPinned
            ? 'Unpin conversation'
            : 'Pin conversation',
        callback: () => unawaited(_togglePinned(context, ref)),
      ),
      muteMenuAction(context, ref, conv.id, conv.muteUntil),
      if (conv.unreadCount > 0)
        ConversationMenuAction(
          label: 'Mark as read',
          icon: Icons.check_circle_outline,
          semanticsLabel: 'Mark conversation as read',
          callback: () => unawaited(_markRead(context, ref)),
        )
      else
        ConversationMenuAction(
          label: 'Mark as unread',
          icon: Icons.mark_chat_unread_outlined,
          semanticsLabel: 'Mark conversation as unread',
          callback: () => unawaited(_markUnread(context, ref)),
        ),
      ConversationMenuAction(
        label: 'Conversation info',
        icon: Icons.info_outline,
        semanticsLabel: 'Open conversation info',
        callback: () => _openConversationInfo(context),
      ),
    ];
    showConversationMenu(
      context: context,
      ref: ref,
      conversation: conv,
      preview: ConversationPreviewText(conversation: conv, fallback: fallback),
      actions: actions,
    );
  }

  Future<void> _togglePinned(BuildContext context, WidgetRef ref) async {
    final pinned = !conv.isPinned;
    // The row may rebuild away before Undo is tapped, so the undo uses the
    // app-wide container, not this widget's ref.
    final container = ProviderScope.containerOf(context, listen: false);
    final dao = container.read(appDatabaseProvider).conversationsDao;
    try {
      await dao.setPinned(conv.id, pinned);
      ref.invalidate(conversationsProvider);
      if (!context.mounted) return;
      showToast(
        context,
        pinned ? 'Pinned' : 'Unpinned',
        onUndo: () async {
          await dao.setPinned(conv.id, !pinned);
          container.invalidate(conversationsProvider);
        },
      );
    } catch (_) {
      if (!context.mounted) return;
      showToast(context, 'Couldn’t update pin.', error: true);
    }
  }

  Future<void> _markRead(BuildContext context, WidgetRef ref) async {
    try {
      await ref.read(messageRepositoryProvider).markConversationRead(conv.id);
      ref.invalidate(conversationsProvider);
      if (!context.mounted) return;
      showToast(context, 'Marked as read');
    } catch (_) {
      if (!context.mounted) return;
      showToast(context, 'Couldn’t mark chat as read.', error: true);
    }
  }

  /// D-2: local only, no receipts change (see ConversationsDao.markUnread).
  Future<void> _markUnread(BuildContext context, WidgetRef ref) async {
    try {
      final container = ProviderScope.containerOf(context, listen: false);
      final dao = container.read(appDatabaseProvider).conversationsDao;
      await dao.markUnread(conv.id);
      ref.invalidate(conversationsProvider);
      if (!context.mounted) return;
      showToast(
        context,
        'Marked as unread',
        onUndo: () async {
          await dao.undoMarkUnread(conv.id);
          container.invalidate(conversationsProvider);
        },
      );
    } catch (_) {
      if (!context.mounted) return;
      showToast(context, 'Couldn’t mark chat as unread.', error: true);
    }
  }

  void _openConversationInfo(BuildContext context) {
    if (conv.isGroup) {
      context.push(AppRoutes.groupSettings, extra: conv);
    } else if (conv.otherUser != null) {
      context.push(AppRoutes.viewProfile, extra: conv.otherUser);
    }
  }
}

/// D-1: the Messages results of one chat, as one card. The chat's face and
/// name once ("4 matches"), then a line per message (text around the match in
/// bold, its time); three show until "Show all" opens the rest in place. Each
/// line opens the chat at that message.
class _MessageHitGroup extends StatefulWidget {
  const _MessageHitGroup({
    super.key,
    required this.conversation,
    required this.hits,
    required this.query,
    required this.onOpen,
  });

  final Conversation conversation;
  final List<MessageSearchHit> hits;
  final String query;
  final ValueChanged<MessageSearchHit> onOpen;

  @override
  State<_MessageHitGroup> createState() => _MessageHitGroupState();
}

class _MessageHitGroupState extends State<_MessageHitGroup> {
  static const _folded = 3;
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final c = widget.conversation;
    final hits = widget.hits;
    final shown = _expanded || hits.length <= _folded
        ? hits
        : hits.take(_folded).toList();
    final count = hits.length == 1 ? '1 match' : '${hits.length} matches';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Material(
        color: t.surface,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              label: '${c.displayName}, $count',
              excludeSemantics: true,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
                child: Row(
                  children: [
                    AppAvatar(
                      url: c.isGroup ? c.iconUrl : c.avatarUrl,
                      initials: nameInitials(c.displayName),
                      radius: 16,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        c.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: t.ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      count,
                      style: TextStyle(fontSize: 11, color: t.inkSoft),
                    ),
                  ],
                ),
              ),
            ),
            for (final hit in shown)
              _MessageHitLine(
                key: ValueKey('message-hit-${hit.localId}'),
                hit: hit,
                query: widget.query,
                onTap: () => widget.onOpen(hit),
              ),
            if (shown.length < hits.length)
              InkWell(
                key: const ValueKey('message-hits-more'),
                onTap: () => setState(() => _expanded = true),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 56),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'Show all ${hits.length}',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: t.accentText,
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else
              const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }
}

/// One message line in a [_MessageHitGroup]. Its text is read from the
/// session body cache through [messageBodyProvider], never kept by Home.
class _MessageHitLine extends ConsumerWidget {
  const _MessageHitLine({
    super.key,
    required this.hit,
    required this.query,
    required this.onTap,
  });

  final MessageSearchHit hit;
  final String query;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final authState = ref.watch(authProvider).valueOrNull;
    final me = authState is AuthAuthenticated ? authState.user.id : null;
    final body = ref.watch(messageBodyProvider(hit.localId)).valueOrNull;
    final prefix = hit.senderId == me ? 'You: ' : '';
    final style = TextStyle(fontSize: 13, color: t.inkSoft);
    final snippet = body == null ? null : messageHitSnippet(body, query);
    final time = chatTileTime(hit.createdAt);
    final text = snippet == null
        ? 'Message'
        : '$prefix${snippet.before}${snippet.match}${snippet.after}';
    return Semantics(
      button: true,
      label: '$text, $time',
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            // Lines up under the name (14 + avatar 32 + 10).
            padding: const EdgeInsets.fromLTRB(56, 6, 14, 6),
            child: Row(
              children: [
                Expanded(
                  child: snippet == null
                      ? Text('Message', maxLines: 1, style: style)
                      : Text.rich(
                          TextSpan(
                            style: style,
                            children: [
                              if (prefix.isNotEmpty) TextSpan(text: prefix),
                              TextSpan(text: snippet.before),
                              TextSpan(
                                text: snippet.match,
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: t.ink,
                                ),
                              ),
                              TextSpan(text: snippet.after),
                            ],
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                ),
                const SizedBox(width: 8),
                Text(time, style: TextStyle(fontSize: 11, color: t.inkSoft)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// D-1: the part of [body] shown in a Messages result: up to 24 characters
/// before the first match (cut with "…"), the match, and the rest. Null when
/// the body has no match (it changed since the search).
@visibleForTesting
({String before, String match, String after})? messageHitSnippet(
  String body,
  String query,
) {
  final flat = body.replaceAll(RegExp(r'\s+'), ' ').trim();
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return null;
  final lower = flat.toLowerCase();
  final at = lower.indexOf(q);
  if (at < 0) return null;
  // A few letters change length when lowered; then indexes don't line up.
  if (lower.length != flat.length) return (before: flat, match: '', after: '');
  final end = at + q.length;
  final before = at > 24
      ? '…${flat.substring(at - 20, at)}'
      : flat.substring(0, at);
  return (
    before: before,
    match: flat.substring(at, end),
    after: flat.substring(end),
  );
}

class _GroupConversationPreview extends ConsumerWidget {
  const _GroupConversationPreview({
    required this.conversation,
    required this.currentUserId,
    required this.fallback,
    required this.style,
  });

  final Conversation conversation;
  final String? currentUserId;
  final String fallback;
  final TextStyle style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lastMessage = ref
        .watch(conversationLastMessageProvider(conversation.id))
        .valueOrNull;
    final senderId = kTextLikeTypes.contains(lastMessage?.type)
        ? lastMessage!.senderId
        : '';
    final lookupId = senderId == currentUserId ? '' : senderId;
    final senderName = ref
        .watch(_groupSenderNameProvider(lookupId))
        .valueOrNull;
    final prefix = senderId.isEmpty
        ? null
        : senderId == currentUserId
        ? 'You'
        : (senderName ?? 'Unknown');

    return Row(
      children: [
        if (prefix != null) ...[
          Flexible(
            child: Text(
              '$prefix:',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              // Chat calm D3: grey, not marigold.
              style: style.copyWith(
                color: context.t.inkSoft,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 4),
        ],
        Expanded(
          child: ConversationPreviewText(
            conversation: conversation,
            fallback: fallback,
            style: style,
          ),
        ),
      ],
    );
  }
}

Color _accessibleOnlineTextColor(BuildContext context) {
  final t = context.t;
  final foreground = t.success.computeLuminance();
  final background = t.surface.computeLuminance();
  final lighter = foreground > background ? foreground : background;
  final darker = foreground > background ? background : foreground;
  final ratio = (lighter + 0.05) / (darker + 0.05);
  return ratio >= 4.5 ? t.success : t.inkSoft;
}
