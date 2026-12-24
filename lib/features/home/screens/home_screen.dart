import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/router/app_router.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_badge.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/menu_card.dart';
import '../../../core/widgets/change_motion.dart';
import '../../../core/widgets/chat_tile.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/floating.dart';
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
import '../../chat/providers/chat_look_provider.dart';
import '../../chat/providers/chat_provider.dart' show userNameProvider;
import '../../../features/chat/providers/message_body_provider.dart';
import '../../../features/chat/widgets/message_body_text.dart';
import '../../../features/chat/widgets/message_context_menu.dart';
import '../../../features/chat/widgets/mute_sheet.dart';
import '../../../features/friend_requests/providers/friend_request_provider.dart';
import '../../../features/mascot/capy_look.dart';
import '../../../features/mascot/capy.dart';
import '../../../features/mascot/chat_capy_pictures.dart';
import '../../../features/mascot/offline_bath_banner.dart';
import '../../../infrastructure/repositories/message_repository_impl.dart';
import '../message_search.dart';
import '../providers/conversations_provider.dart';
import '../providers/friends_provider.dart';
import '../widgets/home_filter_chips.dart';
import '../widgets/home_search_bar.dart';
import 'add_friend_screen.dart';
import '../../../core/widgets/first_line_icon.dart';
import '../../../core/widgets/hit_pad.dart';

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
  late final PopSprings _menu;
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

  // The rows as last built, by chat id ([_tileOf]).
  final Map<String, (Object, Widget)> _tiles = {};
  final _headKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _searchFocusNode = FocusNode();
    _scrollController = ScrollController();
    _menu = PopSprings(vsync: this)
      ..addStatusListener((s) {
        if (s == AnimationStatus.dismissed && mounted) setState(() {});
      });
    // Before a chat can open, so its capybara is there on the first frame.
    ref.read(chatCapyPicturesProvider(CapyLook.current.value));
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
    _menu.still = MediaQuery.disableAnimationsOf(context);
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
      if (!mounted) return;
      switch (next.valueOrNull) {
        case HistoryBackupHome.prompt:
          unawaited(_openHistoryPrompt(
              AppRoutes.historyPrompt, kHistoryPromptShown));
        case HistoryBackupHome.unlock:
          unawaited(_openHistoryPrompt(
              AppRoutes.historyUnlock, kHistoryUnlockShown));
        default:
      }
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
    final historyBackup = ref.watch(historyBackupHomeProvider).valueOrNull;
    final showHistoryLocked = !showBackupBanner &&
        !showUpgradeBanner &&
        historyBackup == HistoryBackupHome.locked;
    final showHistoryPaused = !showBackupBanner &&
        !showUpgradeBanner &&
        historyBackup == HistoryBackupHome.paused;

    // What scrolls away with the chats: notices and the filter chips. The
    // same key in every state of the list, so the chips' pill can glide from
    // one list to the next.
    final head = KeyedSubtree(
      key: _headKey,
      child: Column(
        children: [
          const TopRoom(),
          if (identityNotice != null)
            Padding(
              key: const ValueKey('home-identity-notice'),
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: _BackupBanner(
                copy: identityNotice,
                icon: AppIcons.shield,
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
            locked: showHistoryLocked,
            visible: showBackupBanner ||
                showUpgradeBanner ||
                showHistoryPaused ||
                showHistoryLocked,
            onTap: () => context.push(
              // Not backupPinSetup: the router sends that one back to Home
              // while the key status is fine.
              showHistoryLocked
                  ? AppRoutes.historyUnlock
                  : showHistoryPaused
                  ? AppRoutes.historyPrompt
                  : AppRoutes.backupPinChange,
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
        ],
      ),
    );
    final list = Builder(
      builder: (context) => RefreshIndicator(
        color: t.accent,
        edgeOffset: MediaQuery.paddingOf(context).top,
        onRefresh: _refreshHome,
        child: conversationsAsync.when(
          loading: () => _buildLoadingSkeleton(head),
          error: (error, stackTrace) => _buildErrorState(head),
          data: (allConversations) {
            final hasRenderableConversations = allConversations.any(
              (conversation) =>
                  conversation.type != 'direct' ||
                  conversation.otherUser != null,
            );
            if (friendsAsync.isLoading && !hasRenderableConversations) {
              return _buildLoadingSkeleton(head);
            }
            return _buildList(
              head,
              allConversations,
              friendsAsync.valueOrNull ?? const [],
              friendsHasError: friendsAsync.hasError,
            );
          },
        ),
      ),
    );
    final searchBar = HomeSearchBar(
      controller: _searchController,
      focusNode: _searchFocusNode,
      onChanged: _handleSearchChanged,
      onClear: _restoreSearchScroll,
    );
    final page = Scaffold(
      // Widget sweep D-1 (user pick 2026-11-22, Raycast look): search and new
      // chat float over the list's end. In the body (not bottomNavigationBar)
      // so the bar rides up with the keyboard.
      body: Stack(
        children: [
          Positioned.fill(
            child: FloatingPage(
              title: AppConstants.appName,
              titleStyle: pageTitleStyle(context).copyWith(
                fontSize: AppType.title1,
                height: 34 / AppType.title1,
              ),
              actions: [
                FloatingSurface(
                  child: Row(
                    children: [
                      _RequestsButton(
                        count: pendingCount,
                        onPressed: () =>
                            context.push(AppRoutes.friendRequests),
                      ),
                      _ProfileButton(
                        url: user?.avatarUrl,
                        initials: initialsOf(user?.displayName ?? 'K'),
                        onPressed: () => context.push(AppRoutes.profile),
                      ),
                    ],
                  ),
                ),
              ],
              child: list,
            ),
          ),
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
                  // The "+" is drawn over the page, above the scrim.
                  const SizedBox(width: 12 + kHomeBarHeight),
                ],
              ),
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
      child: Stack(
        children: [
          Positioned.fill(child: page),
          // H-3: scrim over the whole page, card and "+" above it.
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
                        child: const ColoredBox(color: WarmPopTokens.scrim),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            _BarSlot(
              child: Padding(
                padding: const EdgeInsets.only(bottom: kHomeBarHeight + 12),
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
          // Keyed: the menu layer is inserted before it on open, and an
          // unkeyed slot would remount the "+" mid-turn (no turn).
          _BarSlot(
            key: const ValueKey('home-new-chat-slot'),
            child: _NewChatButton(
              open: _menuOpen,
              focusNode: _plusFocus,
              onPressed: _menuOpen ? _closeMenu : _openMenu,
            ),
          ),
        ],
      ),
    );
  }

  /// Opens [route] by itself once; [shown] remembers it.
  Future<void> _openHistoryPrompt(String route, String shown) async {
    final db = ref.read(appDatabaseProvider);
    if (await db.settingsDao.getSetting(shown) != null) return;
    await db.settingsDao.setSetting(shown, 'true');
    if (!mounted) return;
    await context.push(route);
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

  Widget _buildLoadingSkeleton(Widget head) {
    // A7: one group, one breath for every placeholder on Home.
    return SkeletonGroup(
      child: ListView(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 88),
        children: [
          head,
          const Padding(
            padding: EdgeInsets.fromLTRB(28, 16, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Skeleton(width: 56, height: 12, radius: 6),
            ),
          ),
          for (var index = 0; index < 4; index++)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: _HomeSkeletonTile(index: index),
            ),
        ],
      ),
    );
  }

  Widget _emptyPage(Widget head, EmptyState child, {Key? key}) => EmptyPage(
    key: key,
    header: head,
    controller: _scrollController,
    bottom: _listBottom,
    child: child,
  );

  Widget _buildErrorState(Widget head) => _emptyPage(
    head,
    EmptyState(
      act: CapyAct.worried,
      title: "Couldn't load your chats",
      subtitle: kConnectionRetryCopy,
      action: AppButton(
        onPressed: () => unawaited(_refreshHome()),
        child: const Text('Retry'),
      ),
    ),
  );

  Widget _buildList(
    Widget head,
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
      return _buildEmptyList(head);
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
      return _emptyPage(
        head,
        EmptyState(
          act: CapyAct.rest,
          title: 'Nothing found',
          subtitle: 'No chats, friends or messages match “${_query.trim()}”.',
        ),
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

    final children = <Widget>[head];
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
            child: _tileOf(e.$2),
          ),
        ),
      );
    } else if (!searching && _filter != HomeFilter.all) {
      final unread = _filter == HomeFilter.unread;
      return _emptyPage(
        key: const ValueKey('home-filter-empty'),
        head,
        EmptyState(
          title: unread ? 'No unread chats' : 'No group chats yet',
          subtitle: unread ? "You're all caught up." : 'Tap + to start one.',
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
          Padding(
            key: const ValueKey('home-messages-searching'),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Text(
              'Searching messages…',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppType.footnote,
                height: 18 / AppType.footnote,
                color: context.t.inkSoft,
              ),
            ),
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

  /// The same widget as last time while nothing the row shows has changed, so
  /// a new list redraws only the rows that differ. The day counts: a row says
  /// "Yesterday".
  Widget _tileOf(Conversation c) {
    final now = DateTime.now();
    final shows = (c, c.isMuted, now.year, now.month, now.day);
    final last = _tiles[c.id];
    if (last != null && last.$1 == shows) return last.$2;
    final tile = _ConversationTile(conv: c);
    _tiles[c.id] = (shows, tile);
    return tile;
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

  Widget _buildEmptyList(Widget head) => _emptyPage(
    head,
    EmptyState(
      title: 'No chats yet',
      subtitle: 'Add friends to start chatting.',
      action: AppButton(
        onPressed: () => showAddFriendSheet(context, ref),
        child: const Text(kAddFriendCtaLabel),
      ),
    ),
  );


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
              const Icon(AppIcons.addPerson),
              Positioned(
                top: -7,
                right: -8,
                // B6: a new request pops the count on springPop.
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
        width: 48,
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
    this.locked = false,
    required this.visible,
    required this.onTap,
    required this.onDismiss,
  });

  final bool upgrade;
  final bool paused;
  final bool locked;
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
                locked
                    ? 'home-history-locked-banner'
                    : paused
                    ? 'home-history-paused-banner'
                    : upgrade
                    ? 'home-upgrade-banner'
                    : 'home-backup-banner',
              ),
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: locked
                  ? _BackupBanner(
                      copy: kUnlockHistoryBanner,
                      icon: AppIcons.lock,
                      onTap: onTap,
                    )
                  : paused
                  ? _BackupBanner(
                      copy: _BackupBanner.pausedCopy,
                      icon: AppIcons.offline,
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
    this.icon = AppIcons.warning,
    this.dismissLabel = 'Dismiss backup reminder',
  });

  final VoidCallback onTap;

  /// Null for the lasting "paused" and "locked" banners: no close button.
  final VoidCallback? onDismiss;
  final IconData icon;
  final String copy;
  final String dismissLabel;

  static const setupCopy =
      'Set up a recovery key, so you can get your messages back after a reinstall or on a new phone. Tap to start.';
  static const pausedCopy = kHistoryBackupPaused;
  static const upgradeCopy =
      "Your backup uses a short PIN that's easy to guess. Tap to get a recovery key.";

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
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        FirstLineIcon(
                          lineHeight: 18,
                          child: Icon(icon, size: 18, color: t.accentText),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            copy,
                            style: const TextStyle(
                              fontSize: AppType.footnote,
                              height: 18 / AppType.footnote,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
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
                      icon: Icon(AppIcons.close, color: t.inkSoft, size: 20),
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
      // In line with the title, like R9 in Settings.
      padding: const EdgeInsets.fromLTRB(28, 16, 16, 8),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: AppType.caption2,
              fontWeight: FontWeight.w600,
              height: 14 / AppType.caption2,
              letterSpacing: .1,
              color: t.inkSoft,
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
                fontSize: AppType.caption2,
                height: 14 / AppType.caption2,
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

/// The place of the "+" and of its menu, at the right end of the search bar.
/// Over the page, so it follows the keyboard itself; Home needn't rebuild.
class _BarSlot extends StatelessWidget {
  const _BarSlot({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Positioned(
    right: 12,
    bottom: MediaQuery.viewInsetsOf(context).bottom,
    child: SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: 12),
      child: Material(type: MaterialType.transparency, child: child),
    ),
  );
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
            child: const Icon(AppIcons.add, size: 24),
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

/// H-3: the "+" menu card, out of its bottom-right corner like the long-press
/// menu (C6).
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
          icon: AppIcons.addPerson,
          label: 'Add a friend',
          onTap: onAddFriend,
        ),
        SheetActionRow(
          icon: AppIcons.newGroup,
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
      // The gap under a card belongs to it, so no tap between two is lost.
      child: HitPad(
        vertical: 8,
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
      child: HitPad(
        vertical: 8,
        child: Listener(
          onPointerDown: (_) {
            debugPrint('[Msg] TAPDOWN fired conv=${conv.id}');
            unawaited(
              ref
                  .read(messageRepositoryProvider)
                  .predecryptConversation(conv.id),
            );
          },
          child: _ConversationTileContent(conv: conv),
        ),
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
      fontSize: AppType.subheadline,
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
      chatId: conv.id,
      flashKey: conv.lastMessageAt,
      onTap: () => context.push(AppRoutes.chat, extra: conv),
      onLongPress: () => _showConversationMenu(context, ref),
      // D-2: right = read / unread, left = pin / unpin. Same handlers (and
      // toasts) as the long-press sheet, which stays.
      swipeRight: unread
          ? ChatTileSwipeAction(
              icon: AppIcons.markRead,
              label: 'Read',
              semanticsLabel: 'Mark as read',
              onTrigger: () => unawaited(_markRead(context, ref)),
            )
          : ChatTileSwipeAction(
              icon: AppIcons.markUnread,
              label: 'Unread',
              semanticsLabel: 'Mark as unread',
              onTrigger: () => unawaited(_markUnread(context, ref)),
            ),
      swipeLeft: ChatTileSwipeAction(
        icon: conv.isPinned ? AppIcons.pin : AppIcons.pinOn,
        label: conv.isPinned ? 'Unpin' : 'Pin',
        semanticsLabel: conv.isPinned
            ? 'Unpin chat'
            : 'Pin chat',
        onTrigger: () => unawaited(_togglePinned(context, ref)),
      ),
    );
  }

  void _showConversationMenu(BuildContext context, WidgetRef ref) {
    const fallback = 'Tap to open chat';
    final actions = <ConversationMenuAction>[
      ConversationMenuAction(
        label: 'Pin chat',
        icon: conv.isPinned ? AppIcons.pinOn : AppIcons.pin,
        trailing: conv.isPinned ? 'On' : 'Off',
        semanticsLabel: conv.isPinned
            ? 'Unpin chat'
            : 'Pin chat',
        callback: () => unawaited(_togglePinned(context, ref)),
      ),
      muteMenuAction(context, ref, conv.id, conv.muteUntil),
      if (conv.unreadCount > 0)
        ConversationMenuAction(
          label: 'Mark as read',
          icon: AppIcons.checkCircle,
          semanticsLabel: 'Mark chat as read',
          callback: () => unawaited(_markRead(context, ref)),
        )
      else
        ConversationMenuAction(
          label: 'Mark as unread',
          icon: AppIcons.markUnread,
          semanticsLabel: 'Mark chat as unread',
          callback: () => unawaited(_markUnread(context, ref)),
        ),
      ConversationMenuAction(
        label: 'Chat info',
        icon: AppIcons.info,
        semanticsLabel: 'Open chat info',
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
      context.push(AppRoutes.viewProfile, extra: conv);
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
                          fontSize: AppType.body,
                          fontWeight: FontWeight.w600,
                          color: t.ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      count,
                      style: TextStyle(fontSize: AppType.footnote, color: t.inkSoft),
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
                          fontSize: AppType.footnote,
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
    final style = TextStyle(fontSize: AppType.subheadline, color: t.inkSoft);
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
                Text(time, style: TextStyle(fontSize: AppType.caption2, color: t.inkSoft)),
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
    // "Messages hidden" is nobody's message.
    final hidden = ref.watch(
      chatLookProvider(conversation.id).select((l) => l?.hidden ?? true),
    );
    final senderId = !hidden && kTextLikeTypes.contains(lastMessage?.type)
        ? lastMessage!.senderId
        : '';
    final lookupId = senderId == currentUserId ? '' : senderId;
    final senderName = ref
        .watch(userNameProvider(lookupId))
        .valueOrNull;
    final prefix = senderId.isEmpty
        ? null
        : senderId == currentUserId
        ? 'You'
        : (senderName ?? 'Unknown');

    // The name takes at most half; what it leaves goes to the message.
    return LayoutBuilder(
      builder: (context, box) => Row(
        children: [
          if (prefix != null) ...[
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: box.maxWidth / 2),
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
      ),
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
