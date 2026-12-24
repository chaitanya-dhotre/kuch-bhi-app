import 'dart:async';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../voice_body.dart';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/decrypt/body_cache.dart';
import '../../../core/utils/app_haptic.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/change_motion.dart';
import '../../../data/local/database/app_database.dart';
import '../../../domain/entities/conversation.dart';
import '../../../domain/entities/message.dart';
import '../../../infrastructure/repositories/message_repository_impl.dart';
import '../../../services/app_config_service.dart' show p4RaisedProvider;
import '../../../services/signal_providers.dart' show groupChainViewProvider;
import '../../../core/constants/app_strings.dart';
import '../../../services/presence_service.dart';
import '../../../services/fcm_service.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../providers/chat_look_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/message_body_provider.dart';
import '../chat_run_grouping.dart';
import '../message_offline_policy.dart';
import 'album_screen.dart';
import '../widgets/bubble_entrance.dart';
import '../widgets/chat_capybara.dart';
import '../widgets/key_change_card.dart';
import '../../security/key_change_providers.dart';
import '../../security/security_code_screen.dart';
import '../../../core/widgets/app_field.dart' show KeepRoom;
import '../../../core/widgets/floating.dart';
import '../../../core/widgets/status_banner.dart';
import '../../../data/local/database/contact_key_store.dart'
    show keyChangeLineUserId, keyChangeLineTextFor;
import '../../../domain/entities/user.dart';
import '../widgets/chat_look_scope.dart';
import '../widgets/expiry_badge.dart' show ChatBubbleFrame, ChatBubbleGeometry;
import '../widgets/message_bubble.dart';
import '../widgets/message_input.dart';
import '../widgets/pinned_message_banner.dart';
import '../widgets/selection_bar.dart';
import '../../share/send_to.dart' show forwardable;
import '../../share/share_target_screen.dart' show forwardWithPicker;
import '../../groups/screens/group_settings_screen.dart';
import '../../profile/screens/view_profile_screen.dart';
import '../../../core/theme/page_motion.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/skeleton.dart';
import '../../mascot/capy.dart';
import '../../app_lock/app_lock_controller.dart';
import '../../home/message_search.dart' show pendingChatJumpProvider;
import '../show_in_chat.dart' show pendingChatSearchProvider;

/// Account deletion A6: the DM composer slot for a deleted peer.
const kDeletedAccountLock = 'This account was deleted.';

/// Who may send in [conv]: the composer and the share picker (12.1 D6) both
/// ask here, so the rule lives in one place.
bool canSendIn(
  Conversation conv, {
  required String? myRole,
  required bool keyReady,
  bool keyChanged = false, // F3 B4: a DM peer's new code isn't accepted yet
}) => !conv.isGroup
    ? !keyChanged && !(conv.otherUser?.isDeleted ?? false) // deletion A6
    : (myRole == 'left' || !keyReady
          ? false
          : (!conv.onlyAdminsCanMessage || myRole == 'admin'));

// ── Sealed list item ──────────────────────────────────────────────────────

sealed class _ChatItem {}

class _MsgItem extends _ChatItem {
  _MsgItem(
    this.msg,
    this.key, {
    required this.runStart,
    required this.runEnd,
    this.streakStart = true,
    this.album,
    this.leaving = false,
  });

  /// C10: a just-deleted row drawn once more while it closes.
  final bool leaving;

  /// For an album, its earliest row (place and time).
  final Message msg;
  final GlobalKey key;
  final bool runStart;
  final bool runEnd;
  final bool streakStart;

  /// 12.5: the album's rows in order; null for a single message.
  final List<Message>? album;

  Iterable<Message> get rows => album ?? [msg];
}

/// 12.8 B3: tags a selectable row for the drag hit-test.
class _RowTag {
  const _RowTag(this.id);
  final String id;
}

class _DateItem extends _ChatItem {
  _DateItem(this.date);
  final DateTime date;
}

class _HistoryEndItem extends _ChatItem {
  _HistoryEndItem();
}

// ── In-conversation search (Task 9: spec §5.1/§19.1) ─────────────────────
//
// Decrypt-on-query with a 200ms debounce and a per-keystroke cancel token:
// typing a new character bumps the generation, so any in-flight scan aborts
// at its next checkpoint and only the LAST query's results ever land.
// Bodies resolve through the caller-supplied [resolveBody] (production wires
// `messageBodyProvider(id).future` — the provider's own reads); match sets
// live ONLY in this controller (ephemeral) — never in the DB, never written
// back to the shared body cache (search must not rebuild a plaintext store).

typedef ConversationBodyResolver = Future<String?> Function(String messageId);

class ConversationSearchController {
  ConversationSearchController({
    required this.resolveBody,
    this.debounce = const Duration(milliseconds: 200), // motion-allow: search debounce, not motion
  });

  /// Provider read seam — production: `(id) => ref.read(messageBodyProvider(id).future)`.
  final ConversationBodyResolver resolveBody;

  /// Brief-pinned debounce between keystroke and scan start.
  final Duration debounce;

  /// Called on the main isolate with the matching flat-list indices
  /// (chat screen maps them to `_matchItemIndices`).
  void Function(List<int> matchIndices)? onResults;

  /// Instrumented cancel token (brief test 4): incremented every time an
  /// in-flight scan observes that a newer keystroke superseded it.
  @visibleForTesting
  int cancelCount = 0;

  /// Last COMPLETED query's matches — only ever the newest generation's.
  List<int> lastMatches = const [];

  int _generation = 0;
  Timer? _debounceTimer;

  /// Schedules a scan of [candidates] (`(flatIndex, messageId)` pairs)
  /// for [query]. ANY new keystroke bumps the generation first — an
  /// in-flight scan observes the mismatch at its next checkpoint and
  /// aborts (incrementing [cancelCount]) without applying; only the
  /// newest generation ever calls [onResults].
  void setQuery(String query, {required List<(int, String)> candidates}) {
    final generation = ++_generation; // cancel token: supersede in-flight
    _debounceTimer?.cancel();
    if (query.isEmpty) {
      lastMatches = const [];
      _debounceTimer = null;
      onResults?.call(const []);
      return;
    }
    _debounceTimer = Timer(debounce, () {
      _debounceTimer = null;
      unawaited(_scan(query, candidates, generation));
    });
  }

  Future<void> _scan(
    String query,
    List<(int, String)> candidates,
    int generation,
  ) async {
    final needle = query.toLowerCase();
    final matches = <int>[];
    final watch = Stopwatch()..start(); // signal P1 §11: search timing
    for (final (index, messageId) in candidates) {
      if (generation != _generation) {
        cancelCount++; // instrumented abort (brief test 4)
        return;
      }
      final body = await resolveBody(messageId);
      if (generation != _generation) {
        cancelCount++; // superseded while awaiting the body
        return;
      }
      if (body != null && body.toLowerCase().contains(needle)) {
        matches.add(index);
      }
    }
    if (generation != _generation) {
      cancelCount++;
      return;
    }
    lastMatches = matches;
    // Counts and time only, never the query or a body (signal P1 §11).
    debugPrint('[Search] ${candidates.length} rows, ${matches.length} hits, '
        '${watch.elapsedMilliseconds} ms');
    onResults?.call(matches); // ephemeral — nothing persisted anywhere
  }

  void dispose() {
    _generation++;
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }
}

// ── Chat screen ───────────────────────────────────────────────────────────

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key, required this.conversation});
  final Conversation conversation;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen>
    with WidgetsBindingObserver {
  final _scrollCtrl = ScrollController();
  final _searchCtrl = TextEditingController();
  bool _loadingMore = false;
  int _offset = 40;
  bool _searchActive = false;

  /// The lower edge of the top row: the capybara's menu opens under it.
  final _rowHeight = ValueNotifier<double>(0);
  bool _historyExhausted = false;
  bool _historyLoadFailed = false;
  bool _showScrollToLatest = false;
  final Set<String> _selectedMessageIds = <String>{};

  /// 12.8 A2: its own flag, so selection stays open at 0 selected.
  bool _selectionMode = false;

  // B3/B4 drag range: the start row, its new state, the selection before
  // the drag, the finger, and the autoscroll tick.
  final _listKey = GlobalKey();
  final _titleKey = GlobalKey();
  String? _dragAnchor;
  bool _dragOn = true;
  Set<String> _dragBase = const {};
  Offset? _dragPointer;
  Timer? _autoScroll;

  // Match navigation
  List<int> _matchItemIndices = []; // indices into _items (the flat list)
  int _matchIndex = 0;
  bool _searchPending = false;
  // The last answer was "Nothing found": the next one waits behind
  // "Searching…" instead of flashing the list.
  bool _foundNothing = false;
  // X8b (§H): the search outlived its grace, so "Searching…" may show.
  bool _searchSlow = false;
  Timer? _searchSlowTimer;

  // Keys per message for scroll-to
  final Map<String, GlobalKey> _msgKeys = {};
  String? _flashMessageId;
  int _flashGeneration = 0;
  Timer? _flashTimer;

  // Cached items list so scroll helpers can access it
  List<_ChatItem> _items = [];

  // The message the list starts at after a far jump; null = the newest
  // ([_hopTo]). Its place in _items, the jump that is running, and whether
  // the list waits unseen for the new place. A new start is a new list
  // (_start): the old one would walk through every row to get there.
  String? _anchorId;
  int _anchorAt = 0;
  int _start = 0;
  int _hop = 0;
  bool _hopping = false;

  // The rows as last built, by message id: what one shows, its album, itself.
  final Map<String, (Object, List<Message>?, Widget)> _rows = {};

  final Map<String, String> _senderNameCache = {};

  // Motion C1–C3 (entrances once per id), C7 (count while scrolled up) and
  // C10 (rows that just left, with their old slot and a safety timer).
  final _entrances = ChatEntrances();
  int _newBelow = 0;
  List<_MsgItem> _lastMsgItems = const [];
  final Map<String, (_MsgItem, int)> _leaving = {};
  final Map<String, Timer> _leaveTimers = {};
  /// The height of the top row and the notices under it, which lie over the
  /// list. Starts at the row's usual height, so an opening chat is laid out
  /// once.
  late final _topRoom = ValueNotifier<double>(
    MediaQuery.paddingOf(context).top + 56,
  );

  bool get _atBottom =>
      !_scrollCtrl.hasClients || _scrollCtrl.position.extentBefore < 40;

  ProviderSubscription<AsyncValue<List<Message>>>? _markReadSub;
  ProviderSubscription<({String conversationId, String localId})?>? _jumpSub;
  ProviderSubscription<String?>? _searchSub;

  /// T9 in-conversation search: 200ms debounce + per-keystroke cancel;
  /// bodies resolve through the provider (its own reads only).
  late final ConversationSearchController _search;

  // Collapses the rapid messages-stream burst (rowCount 1→N during a backfill,
  // plus the per-message re-emits) into a SINGLE server round-trip. Without
  // this, every emit called `markConversationRead` — which writes a `read_at`
  // receipt for each message → fired the receipts subscription → which
  // re-ran reconcile → receipts flood. The open chat kept "running" forever.
  Timer? _markReadDebounce;

  // Read once in initState: `ref` is unusable in dispose, which must leave.
  late final PresenceService _pres;
  String get _cid => widget.conversation.id;

  /// The body provider is auto-disposed: a bare `ref.read(...future)` lets
  /// it be dropped before an uncached body resolves, and that future never
  /// completes, which stalled the whole search at 0/0. Hold it while
  /// waiting, and cap each wait so one stuck body can't stall the rest.
  Future<String?> _resolveSearchBody(String id) async {
    final keepAlive = ref.listenManual(messageBodyProvider(id), (_, __) {});
    try {
      final body = await ref
          .read(messageBodyProvider(id).future)
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
      // D-3: a voice body's level glyphs are never searchable text.
      return body == null ? null : voiceBodyText(body);
    } catch (_) {
      return null; // a failed lookup counts as no body, so the search still ends
    } finally {
      keepAlive.close();
    }
  }

  @override
  void initState() {
    super.initState();
    _pres = ref.read(presenceServiceProvider);
    _search = ConversationSearchController(
      resolveBody: _resolveSearchBody,
    );
    _search.onResults = (matches) {
      if (!mounted) return;
      _searchSlowTimer?.cancel();
      setState(() {
        _matchItemIndices = matches;
        _matchIndex = 0;
        _searchPending = false;
        _searchSlow = false;
        _foundNothing = matches.isEmpty;
      });
      if (matches.isNotEmpty) _scrollToMatch(0);
    };
    FcmService.activeConversationId = _cid;
    WidgetsBinding.instance.addObserver(this);
    _scrollCtrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _enter();
      if (!mounted) return;
      // Widget sweep D-1: opened from a Home message hit.
      final jump = ref.read(pendingChatJumpProvider);
      if (jump != null && jump.conversationId == _cid) {
        ref.read(pendingChatJumpProvider.notifier).state = null;
        unawaited(_jumpFromHome(jump.localId));
      }
      // D-10: the media viewer's "show in chat" while this chat is open
      // under it (directly, or under an album / Media & docs).
      _jumpSub = ref.listenManual(pendingChatJumpProvider, (_, next) {
        if (!mounted || next == null || next.conversationId != _cid) return;
        ref.read(pendingChatJumpProvider.notifier).state = null;
        _closeAbove();
        unawaited(_jumpFromHome(next.localId));
      });
      // "Search in this chat" on the page behind the name.
      _searchSub = ref.listenManual(pendingChatSearchProvider, (_, next) {
        if (!mounted || next != _cid) return;
        ref.read(pendingChatSearchProvider.notifier).state = null;
        _closeAbove();
        setState(() => _searchActive = true);
      }, fireImmediately: true);
      _markReadSub =ref.listenManual(messagesProvider(_cid), (_, next) {
        if (!mounted) return;
        if (!next.hasValue || next.value!.isEmpty) return;
        // Debounce: reset the clock on every emit; only the LAST emit (after
        // ~1.5s of quiet) actually marks read. This collapses an initial
        // 30-message backfill from ~30 server round-trips into 1.
        _markReadDebounce?.cancel();
        _markReadDebounce = Timer(const Duration(milliseconds: 1500), () async {
          if (!mounted) return;
          // In the background nobody has seen it: a mark here would start its
          // disappearing clock. `_enter` marks on resume.
          final state = WidgetsBinding.instance.lifecycleState;
          if (state != null && state != AppLifecycleState.resumed) return;
          await ref.read(appLockProvider.notifier).whenUnlocked();
          if (mounted) {
            ref.read(messageRepositoryProvider).markConversationRead(_cid);
          }
        });
      });
    });
  }

  @override
  void dispose() {
    if (FcmService.activeConversationId == _cid) {
      FcmService.activeConversationId = null;
    }
    _search.dispose();
    _searchSlowTimer?.cancel();
    _flashTimer?.cancel();
    _autoScroll?.cancel();
    _entrances.dispose();
    for (final t in _leaveTimers.values) {
      t.cancel();
    }
    _markReadSub?.close();
    _jumpSub?.close();
    _searchSub?.close();
    _markReadDebounce?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _scrollCtrl.dispose();
    _topRoom.dispose();
    _rowHeight.dispose();
    _searchCtrl.dispose();
    _pres.leaveChat(_cid);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      FcmService.activeConversationId = _cid;
      _enter();
    }
    if (s == AppLifecycleState.paused || s == AppLifecycleState.inactive) {
      FcmService.activeConversationId = null;
      _pres.leaveChat(_cid);
    }
  }

  /// Brings this chat back to the front.
  void _closeAbove() {
    final route = ModalRoute.of(context);
    if (route != null) Navigator.of(context).popUntil((r) => r == route);
  }

  Future<void> _enter() async {
    await pageArrived(context);
    if (!mounted) return;
    await ref.read(appLockProvider.notifier).whenUnlocked();
    if (!mounted) return;
    await ref.read(messageRepositoryProvider).markConversationRead(_cid);
    await _pres.enterChat(_cid);
  }

  void _onScroll() {
    if (!_scrollCtrl.hasClients) return;
    final position = _scrollCtrl.position;
    final awayFromLatest = position.extentBefore > position.viewportDimension;
    if (awayFromLatest != _showScrollToLatest && mounted) {
      setState(() {
        _showScrollToLatest = awayFromLatest;
        if (!awayFromLatest) _newBelow = 0;
      });
    }
    // A failed page waits for Retry instead of refetching on every scroll tick.
    if (position.pixels >= position.maxScrollExtent - 200 &&
        !_historyExhausted &&
        !_historyLoadFailed) {
      _loadMore();
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore) return;
    setState(() {
      _loadingMore = true;
      _historyLoadFailed = false;
    });
    try {
      final more = await ref
          .read(messageRepositoryProvider)
          .loadMoreMessages(_cid, _offset);
      _offset += 40;
      if (!more) _historyExhausted = true;
    } catch (_) {
      // Offset stays put so Retry refetches the same page (bug §1.3).
      _historyLoadFailed = true;
    }
    if (mounted) setState(() => _loadingMore = false);
  }

  // ── Build flat item list with date separators ─────────────────────────

  List<_ChatItem> _buildItems(List<Message> all) {
    final items = <_ChatItem>[];
    // 12.5 A2/A5: an album is one entry, placed and timed by its earliest
    // row; run flags see it as one message.
    final units = groupChatUnits(all);
    final messages = [for (final u in units) u.anchor];
    final runFlags = computeChatRunFlags(messages);
    for (int i = 0; i < messages.length; i++) {
      final msg = messages[i];
      final key = _msgKeys.putIfAbsent(msg.localId, () => GlobalKey());
      items.add(
        _MsgItem(
          msg,
          key,
          runStart: runFlags[i].runStart,
          runEnd: runFlags[i].runEnd,
          streakStart: runFlags[i].streakStart,
          album: units[i].isAlbum ? units[i].rows : null,
        ),
      );

      final next = i + 1 < messages.length ? messages[i + 1] : null;
      if (next == null || !_sameDay(msg.createdAt, next.createdAt)) {
        items.add(_DateItem(msg.createdAt));
      }
    }
    _trackLeaving(items);
    if (_historyExhausted) items.add(_HistoryEndItem());
    _anchorAt = _anchorIndex(_items, items);
    _items = items;
    return items;
  }

  /// C10: one or two rows gone since the last build (not the oldest one,
  /// which a window trim drops) are drawn once more in their old slot while
  /// they close. More at once (a multi-delete) just go (L5).
  void _trackLeaving(List<_ChatItem> items) {
    final now = [for (final i in items) if (i is _MsgItem) i];
    final ids = {for (final m in now) m.msg.localId};
    final gone = <(_MsgItem, int)>[
      for (var i = 0; i < _lastMsgItems.length - 1; i++)
        if (!ids.contains(_lastMsgItems[i].msg.localId) &&
            !_leaving.containsKey(_lastMsgItems[i].msg.localId))
          (_lastMsgItems[i], i),
    ];
    final vanishedOldest = _lastMsgItems.isNotEmpty &&
        !ids.contains(_lastMsgItems.last.msg.localId);
    _lastMsgItems = now;
    if (now.isNotEmpty && gone.isNotEmpty && gone.length <= 2 && !vanishedOldest) {
      for (final (item, slot) in gone) {
        final id = item.msg.localId;
        _leaving[id] = (
          _MsgItem(
            item.msg,
            item.key,
            runStart: item.runStart,
            runEnd: item.runEnd,
            streakStart: item.streakStart,
            album: item.album,
            leaving: true,
          ),
          slot,
        );
        // A row never built (off screen) never reports back.
        _leaveTimers[id] = Timer(WarmPopTokens.motionSlow, () => _dropLeaving(id));
      }
    }
    for (final (ghost, slot) in _leaving.values) {
      if (ids.contains(ghost.msg.localId)) continue;
      // Slot counts message rows; date rows sit between them.
      var at = 0, seen = 0;
      while (at < items.length && seen < slot) {
        if (items[at] is _MsgItem) seen++;
        at++;
      }
      items.insert(at, ghost);
    }
  }

  void _dropLeaving(String id) {
    _leaveTimers.remove(id)?.cancel();
    if (_leaving.remove(id) != null && mounted) setState(() {});
  }

  bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  // ── Search helpers ────────────────────────────────────────────────────

  void _onSearchChanged(String q, List<Message> messages) {
    setState(() {
      _matchIndex = 0;
      _searchPending = q.trim().isNotEmpty;
      if (!_searchPending) {
        _matchItemIndices = [];
        _foundNothing = false;
        _searchSlow = false;
        _searchSlowTimer?.cancel();
      } else if (!_searchSlow) {
        // Grace (§H decision 4): restarted per keystroke; once "Searching…"
        // shows it stays until an answer, so typing never flashes the list.
        _searchSlowTimer?.cancel();
        _searchSlowTimer = Timer(
          _search.debounce + const Duration(milliseconds: 300), // motion-allow: search grace, not motion
          () {
            if (mounted && _searchPending) setState(() => _searchSlow = true);
          },
        );
      }
    });
    // T9: debounced, cancellable decrypt-on-query over RESOLVED bodies —
    // results arrive via the controller's onResults (ephemeral index list).
    // Mascot §J2.5: a sticker's body "Sticker: hi" would match "hi".
    final candidates = <(int, String)>[
      for (var i = 0; i < _items.length; i++)
        if (_items[i] case _MsgItem(:final msg) when msg.type != 'sticker')
          (i, msg.localId),
    ];
    _search.setQuery(q, candidates: candidates);
  }

  void _scrollToMatch(int index) {
    if (_matchItemIndices.isEmpty ||
        index < 0 ||
        index >= _matchItemIndices.length) {
      return;
    }
    setState(() => _matchIndex = index);
    final flatIndex = _matchItemIndices[index];
    final item = _items[flatIndex];
    unawaited(_scrollToFlatIndex(flatIndex).then((_) {
      if (mounted && item is _MsgItem) _flashMessage(item.msg.localId);
    }));
  }

  void _nextMatch() => _scrollToMatch(
    (_matchIndex + 1) %
        (_matchItemIndices.isEmpty ? 1 : _matchItemIndices.length),
  );

  void _prevMatch() => _scrollToMatch(
    (_matchIndex -
            1 +
            (_matchItemIndices.isEmpty ? 1 : _matchItemIndices.length)) %
        (_matchItemIndices.isEmpty ? 1 : _matchItemIndices.length),
  );

  int _findFlatIndex(Message msg) {
    for (int i = 0; i < _items.length; i++) {
      final item = _items[i];
      if (item is _MsgItem && unitHolds(item.rows, msg)) return i;
    }
    return -1;
  }

  /// Centres the item at [flatIndex] in the reversed list. One that is built
  /// is scrolled to; one further away becomes the list's start ([_hopTo]).
  Future<void> _scrollToFlatIndex(int flatIndex) async {
    // The list may be on its way back in place of "Searching…".
    if (!_scrollCtrl.hasClients) await WidgetsBinding.instance.endOfFrame;
    if (!mounted || !_scrollCtrl.hasClients) return;
    if (flatIndex >= _items.length) return;
    final target = _items[flatIndex];
    if (target is! _MsgItem) return;
    final near = target.key.currentContext;
    if (near != null) {
      await _glideTo(near);
      // After "Searching…" the rows are new, and the ones below this one grow
      // once their reactions are there, which pushes it up: set it right.
      final settled =
          near.mounted &&
          _scrollCtrl.hasClients &&
          !_scrollCtrl.position.isScrollingNotifier.value;
      return settled ? _glideTo(near) : null;
    }
    final shown = _items.indexWhere(
      (i) => i is _MsgItem && i.key.currentContext != null,
    );
    await _hopTo(target.msg.localId, older: flatIndex > shown);
  }

  Future<void> _glideTo(BuildContext row) async {
    final to = _middleOf(row.findRenderObject()!);
    if ((to - _scrollCtrl.position.pixels).abs() < 1) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _scrollCtrl.jumpTo(to);
      return;
    }
    await _scrollCtrl.animateTo(
      to,
      duration: WarmPopTokens.motionBase,
      curve: WarmPopTokens.curveMove,
    );
  }

  /// The offset that shows [row] in the middle of what can be seen: the top
  /// row and its notices lie over the list.
  double _middleOf(RenderObject row) {
    final pos = _scrollCtrl.position;
    final middle = RenderAbstractViewport.of(row).getOffsetToReveal(row, .5);
    return (middle.offset + _topRoom.value / 2).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
  }

  /// Shows [anchorId] in the middle without building what lies between: a
  /// scroll there would lay out every message on the way, a third of a second
  /// in one frame. The new place fades in and glides the last bit, from the
  /// side it lies on. Null = the newest message, at the bottom.
  Future<void> _hopTo(String? anchorId, {required bool older}) async {
    final hop = ++_hop;
    bool stale() => !mounted || hop != _hop || !_scrollCtrl.hasClients;
    setState(() {
      _anchorId = anchorId;
      _start++;
      _hopping = true;
    });
    _scrollCtrl.jumpTo(0);
    await WidgetsBinding.instance.endOfFrame;
    if (stale()) {
      if (mounted && hop == _hop) setState(() => _hopping = false);
      return;
    }
    final box = _msgKeys[anchorId]?.currentContext?.findRenderObject();
    final pos = _scrollCtrl.position;
    double inside(double pixels) =>
        pixels.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    final rest = box == null ? inside(0) : _middleOf(box);
    final glide = pos.viewportDimension * (older ? -.3 : .3);
    final still = MediaQuery.disableAnimationsOf(context);
    if (!still) _scrollCtrl.jumpTo(inside(rest + glide));
    setState(() => _hopping = false);
    if (still || pos.pixels == rest) {
      _scrollCtrl.jumpTo(rest);
    } else {
      await _scrollCtrl.animateTo(
        rest,
        duration: WarmPopTokens.motionSlow,
        curve: WarmPopTokens.curveEnter,
      );
    }
    if (!stale()) _releaseAnchor();
  }

  /// At the newest message the list starts there again, so a new one pushes
  /// the others up instead of landing out of sight.
  void _releaseAnchor() {
    if (!mounted || _anchorId == null || _hopping) return;
    if (!_scrollCtrl.hasClients) return;
    if (_scrollCtrl.position.extentBefore > .5) return;
    setState(() {
      _anchorId = null;
      _start++;
    });
    _scrollCtrl.jumpTo(0);
  }

  /// After the frame: a scroll can end while the list is being laid out.
  bool _onScrollEnd(ScrollEndNotification _) {
    if (_anchorId != null) {
      WidgetsBinding.instance
        ..addPostFrameCallback((_) => _releaseAnchor())
        ..ensureVisualUpdate();
    }
    return false;
  }

  void _goToLatest() {
    final pos = _scrollCtrl.position;
    if (_anchorId != null || pos.extentBefore > 3 * pos.viewportDimension) {
      unawaited(_hopTo(null, older: false));
    } else {
      unawaited(
        _scrollCtrl.animateTo(
          0,
          duration: motionOf(context, WarmPopTokens.motionBase),
          curve: WarmPopTokens.curveMove,
        ),
      );
    }
  }

  /// The anchor's place in [items]. When its row is gone, the next one still
  /// there takes over, so the screen stays where it is.
  int _anchorIndex(List<_ChatItem> before, List<_ChatItem> items) {
    if (_anchorId == null) return 0;
    int at(String? id) =>
        items.indexWhere((i) => i is _MsgItem && i.msg.localId == id);
    final now = at(_anchorId);
    if (now >= 0) return now;
    final was = before.indexWhere(
      (i) => i is _MsgItem && i.msg.localId == _anchorId,
    );
    if (was >= 0) {
      final older = before.skip(was + 1);
      final newer = before.take(was).toList().reversed;
      for (final i in older.followedBy(newer).whereType<_MsgItem>()) {
        final next = at(i.msg.localId);
        if (next < 0) continue;
        _anchorId = i.msg.localId;
        return next;
      }
    }
    _anchorId = null;
    return 0;
  }

  /// Unified jump for search/star/reply/pin. If the target is not in the
  /// loaded window, fetch it from the server, wait for the stream to emit
  /// it, then scroll precisely. Never bails silently (B3).
  Future<void> _jumpToMessage(Message msg) async {
    var flatIndex = _findFlatIndex(msg);
    if (flatIndex < 0 && msg.serverId != null) {
      final findingTimer = Timer(const Duration(seconds: 1), () {
        if (!mounted) return;
        showToast(context, 'Finding message…');
      });
      try {
        await ref
            .read(messageRepositoryProvider)
            .fetchAndCacheSingleMessage(msg.serverId!, _cid);
      } catch (e) {
        findingTimer.cancel();
        if (mounted) {
          showToast(context, 'Message not found in this chat', error: true);
        }
        return;
      }
      findingTimer.cancel();
      for (var i = 0; i < 20 && flatIndex < 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (!mounted) return;
        flatIndex = _findFlatIndex(msg);
      }
    }
    if (flatIndex < 0) {
      if (mounted) {
        showToast(context, 'Message not found in this chat', error: true);
      }
      return;
    }
    await _scrollToFlatIndex(flatIndex);
    if (!mounted) return;
    // The row's own id: a starred message can carry its server id instead.
    final row = _items
        .whereType<_MsgItem>()
        .expand((item) => item.rows)
        .where((r) => unitHolds([r], msg))
        .firstOrNull;
    _flashMessage((row ?? msg).localId);
  }

  /// C14: which photo of [album] the current jump is for.
  ({int tile, int token})? _albumJump(List<Message>? album) {
    final tile = album?.indexWhere((r) => r.localId == _flashMessageId) ?? -1;
    return tile < 0 ? null : (tile: tile, token: _flashGeneration);
  }

  /// D-1: waits for the opened chat's rows to be built, then uses the same
  /// jump + flash as search, stars and replies. [id] is the message's id on
  /// this phone or, for a starred one, on the server.
  Future<void> _jumpFromHome(String id) async {
    for (var i = 0; i < 50; i++) {
      if (!mounted) return;
      final rows = ref.read(messagesProvider(_cid)).valueOrNull;
      final msg = rows
          ?.where((m) => m.localId == id || m.serverId == id)
          .firstOrNull;
      if (rows != null && msg == null) {
        // Not on this phone yet: the jump fetches it first.
        return _jumpToMessage(
          Message(
            localId: id,
            serverId: id,
            conversationId: _cid,
            senderId: '',
            type: 'text',
            status: 'sent',
            createdAt: DateTime.now(),
          ),
        );
      }
      if (msg != null && _findFlatIndex(msg) >= 0) {
        await WidgetsBinding.instance.endOfFrame;
        if (mounted) await _jumpToMessage(msg);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (mounted) {
      showToast(context, 'Message not found in this chat', error: true);
    }
  }

  void _flashMessage(String localId) {
    _flashTimer?.cancel();
    setState(() {
      _flashMessageId = localId;
      _flashGeneration++;
    });
    _flashTimer = Timer(const Duration(milliseconds: 450), () {
      if (!mounted || _flashMessageId != localId) return;
      setState(() => _flashMessageId = null);
    });
  }

  // ── Selection (12.8) ──────────────────────────────────────────────────

  bool _isSelected(_MsgItem item) =>
      item.rows.any((r) => _selectedMessageIds.contains(r.localId));

  /// E1: an album selects as one unit.
  void _mark(Set<String> into, _MsgItem item, bool on) {
    final ids = item.rows.map((r) => r.localId);
    on ? into.addAll(ids) : into.removeAll(ids);
  }

  void _enterSelection(_MsgItem item) {
    setState(() {
      _selectionMode = true;
      _mark(_selectedMessageIds, item, true);
    });
    // A1: keyboard down, draft kept. After the frame, because the menu's
    // pop hands focus back to the composer.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => FocusManager.instance.primaryFocus?.unfocus(),
    );
  }

  void _toggle(_MsgItem item) =>
      setState(() => _mark(_selectedMessageIds, item, !_isSelected(item)));

  void _exitSelection() {
    _endDrag();
    setState(() {
      _selectionMode = false;
      _selectedMessageIds.clear();
    });
  }

  /// B3: the selectable row under [global], found by hit-testing the list
  /// for the [MetaData] each message row carries.
  String? _rowAt(Offset global) {
    final box = _listKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final result = BoxHitTestResult();
    box.hitTest(result, position: box.globalToLocal(global));
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderMetaData && target.metaData is _RowTag) {
        return (target.metaData as _RowTag).id;
      }
    }
    return null;
  }

  int _indexOf(String id) => _items.indexWhere(
    (it) => it is _MsgItem && it.msg.localId == id,
  );

  void _tapRow(TapUpDetails d) {
    final id = _rowAt(d.globalPosition);
    final i = id == null ? -1 : _indexOf(id);
    if (i >= 0) _toggle(_items[i] as _MsgItem);
  }

  /// B2: a long-press while selecting toggles its row and starts a range
  /// that takes the row's new state.
  void _startDrag(LongPressStartDetails d) {
    final id = _rowAt(d.globalPosition);
    final i = id == null ? -1 : _indexOf(id);
    if (i < 0) return;
    appHaptic(HapticsType.selection);
    _autoScroll?.cancel();
    _dragAnchor = id;
    _dragBase = {..._selectedMessageIds};
    _dragOn = !_isSelected(_items[i] as _MsgItem);
    _dragPointer = d.globalPosition;
    _applyRange(id!);
    _autoScroll = Timer.periodic(
      const Duration(milliseconds: 16), // motion-allow: autoscroll tick
      (_) => _autoScrollTick(),
    );
  }

  void _moveDrag(Offset global) {
    if (_dragAnchor == null) return;
    _dragPointer = global;
    // A finger past the list's edge still follows the edge row (B4).
    final box = _listKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final local = box.globalToLocal(global);
    final id = _rowAt(
      box.localToGlobal(
        Offset(
          local.dx,
          local.dy.clamp(_topRoom.value + 1, box.size.height - 1),
        ),
      ),
    );
    // Over a date row: the range stays where it was.
    if (id != null) _applyRange(id);
  }

  /// Rows between the start and [toId] take the drag's state; every other
  /// row is what it was before the drag.
  void _applyRange(String toId) {
    final from = _indexOf(_dragAnchor!);
    if (from < 0) return _endDrag(); // F6: the start row expired
    final to = _indexOf(toId);
    if (to < 0) return;
    final next = {..._dragBase};
    for (var i = math.min(from, to); i <= math.max(from, to); i++) {
      final item = _items[i];
      if (item is _MsgItem && item.msg.type != 'system') {
        _mark(next, item, _dragOn);
      }
    }
    setState(
      () => _selectedMessageIds
        ..clear()
        ..addAll(next),
    );
  }

  /// B4: a finger in the top or bottom 64dp of what can be seen scrolls that
  /// way, from 0 at the band's inner edge to 1600 dp/s at the outer one.
  void _autoScrollTick() {
    final box = _listKey.currentContext?.findRenderObject() as RenderBox?;
    final pointer = _dragPointer;
    if (box == null || pointer == null || !_scrollCtrl.hasClients) return;
    const band = 64.0;
    const maxSpeed = 1600.0;
    final y = box.globalToLocal(pointer).dy - _topRoom.value;
    final h = box.size.height - _topRoom.value;
    // Reversed list: older history (up the screen) is +pixels.
    final speed = y < band
        ? (band - y).clamp(0.0, band) / band * maxSpeed
        : y > h - band
        ? -(y - (h - band)).clamp(0.0, band) / band * maxSpeed
        : 0.0;
    if (speed == 0) return;
    final pos = _scrollCtrl.position;
    final next = (pos.pixels + speed * 0.016).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (next == pos.pixels) return;
    _scrollCtrl.jumpTo(next);
    _moveDrag(pointer);
  }

  void _endDrag() {
    _autoScroll?.cancel();
    _autoScroll = null;
    _dragAnchor = null;
    _dragPointer = null;
  }

  /// D7: the selection resolved against the current list, oldest first; an
  /// album brings every row it has now.
  List<Message> _selectedRows() {
    final messages = ref.read(messagesProvider(_cid)).valueOrNull ?? [];
    final albums = {
      for (final m in messages)
        if (m.albumId != null && _selectedMessageIds.contains(m.localId))
          m.albumId,
    };
    return [
      for (final m in messages.reversed)
        if (_selectedMessageIds.contains(m.localId) ||
            albums.contains(m.albumId))
          m,
    ];
  }

  /// D2: a text whose body is on the phone (not deleted, not undecryptable).
  static bool _copyable(Message m) =>
      m.type == 'text' &&
      !m.isDeletedForEveryone &&
      m.decryptState != 'key_missing' &&
      m.decryptState != 'failed';

  Future<void> _copySelected() async {
    final rows = _selectedRows();
    final texts = <String>[];
    for (final m in rows.where(_copyable)) {
      final body = bodyCache.get(m.localId) ?? await _resolveSearchBody(m.localId);
      if (body != null && body.isNotEmpty) texts.add(body);
    }
    if (!mounted || texts.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: texts.join('\n\n')));
    if (!mounted) return;
    final n = texts.length;
    showToast(
      context,
      n < rows.length
          ? 'Copied $n of ${rows.length}. Only text is copied.'
          : n == 1
          ? 'Copied'
          : 'Copied $n messages',
    );
    _exitSelection();
  }

  Future<void> _starSelected() async {
    final starrable = [
      for (final m in _selectedRows())
        if (!m.isDeletedForEveryone) m,
    ];
    if (starrable.isEmpty) return _exitSelection();
    final unstar = starrable.every((m) => m.isStarred);
    final ids = [
      for (final m in starrable)
        if (unstar || !m.isStarred) m.localId,
    ];
    final repo = ref.read(messageRepositoryProvider);
    await repo.setStarred(ids, !unstar);
    if (!mounted) return;
    final n = ids.length;
    final verb = unstar ? 'Unstarred' : 'Starred';
    // W17: only an unstar offers Undo (D-9 lists unstar, not star).
    showToast(
      context,
      n == 1 ? verb : '$verb $n messages',
      onUndo: unstar ? () => unawaited(repo.setStarred(ids, true)) : null,
    );
    _exitSelection();
  }

  /// D-6 (W10): the forwardable rows go through the Send to picker; the
  /// selection ends only once something was sent.
  Future<void> _forwardSelected() async {
    final rows = _selectedRows().where(forwardable).toList();
    if (rows.isEmpty) return;
    if (await forwardWithPicker(context, rows) && mounted) _exitSelection();
  }

  Future<void> _deleteSelected({
    required String myId,
    required bool isLeft,
  }) async {
    final rows = _selectedRows();
    if (rows.isEmpty) return _exitSelection();
    final deleted = await deleteSelectedMessages(
      context,
      ref,
      rows,
      // D5: per row as it is when the delete is confirmed.
      current: _selectedRows,
      // D4 / decision 10: all yours and still a member.
      canDeleteForEveryone: !isLeft && rows.every((m) => m.senderId == myId),
    );
    if (deleted && mounted) _exitSelection();
  }

  // ── Build ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final convAsync = ref.watch(conversationStreamProvider(_cid));
    final conv = convAsync.asData?.value ?? widget.conversation;
    final messagesAsync = ref.watch(messagesProvider(_cid));
    final otherUserId = conv.otherUser?.id;
    var presence = otherUserId != null
        ? ref
              .watch(_presenceProvider((userId: otherUserId, convId: _cid)))
              .asData
              ?.value
        : null;
    // Whoever doesn't show their typing sees nobody's.
    if (!(ref.watch(showTypingProvider).valueOrNull ?? false)) {
      presence = presence?.withoutTyping;
    }

    final myId = ref.watch(currentUserIdProvider).asData?.value ?? '';
    final isSending = ref.watch(sendMessageProvider);
    final activeReply = ref.watch(replyProvider(_cid));
    final isOnline = ref.watch(isOnlineProvider).value ?? true;
    final look = ref.watch(chatLookProvider(_cid));
    final times = look?.times ?? false;
    final messages = messagesAsync.asData?.value ?? [];
    if (messagesAsync.hasValue) {
      _newBelow += _entrances.observe(
        messages,
        myId: myId,
        atBottom: _atBottom,
      );
    }
    final items = _buildItems(messages);

    // ── Group-specific reactive state ─────────────────────────
    final membersAsync = ref.watch(groupMembersProvider(_cid));
    final members = membersAsync.asData?.value ?? [];
    final myMember = members.where((m) => m.id == myId).firstOrNull;
    final isLeft = myMember?.groupRole == 'left';
    final memberCount = conv.isGroup
        ? members.where((m) => m.groupRole != 'left').length
        : 0;

    // Group-key readiness: a just-joined member holds no key until an admin
    // device rotates. Keyless -> composer off + explanatory banner (spec D3).
    final keyReady = !conv.isGroup
        ? true
        : (ref.watch(groupKeyReadyProvider(_cid)).asData?.value ?? false);

    // Audit F3: a DM peer whose security code changed (spec B4), and in a
    // group the member whose change blocks someone (spec C3).
    final peerKey = !conv.isGroup && otherUserId != null
        ? ref.watch(contactKeyProvider(otherUserId)).asData?.value
        : null;
    final keyChanged = peerKey?.isPending ?? false;
    // Signal P4: a forced change not verified, or (after the P4 raise) a
    // friend with no confirmed identity key, replaces the composer.
    final blockedText = conv.isGroup || otherUserId == null
        ? null
        : blockedComposerText(
            pin: peerKey,
            p4Raised: ref.watch(p4RaisedProvider),
            name: conv.displayName,
          );
    final pendingIds = conv.isGroup
        ? (ref.watch(pendingKeyUserIdsProvider).asData?.value ?? const {})
        : const <String>{};
    final pendingMembers = members
        .where(
          (m) =>
              m.id != myId &&
              m.groupRole != 'left' &&
              pendingIds.contains(m.id),
        )
        .toList();
    final iAmAdmin = myMember?.groupRole == 'admin';
    final pendingAdmin = pendingMembers
        .where((m) => m.groupRole == 'admin')
        .firstOrNull;
    final User? bannerUser = !conv.isGroup || isLeft
        ? null
        : (!keyReady && pendingAdmin != null
              ? pendingAdmin
              : (iAmAdmin ? pendingMembers.firstOrNull : null));
    final blockedBy = (!keyReady && bannerUser == pendingAdmin)
        ? bannerUser
        : null;

    // Signal P5 (§9): a forked chain stops sending in this group.
    final chainFork = conv.isGroup &&
        (ref.watch(groupChainViewProvider(_cid)).asData?.value?.state.fork ?? false);

    final canSend = !chainFork && canSendIn(
      conv,
      myRole: myMember?.groupRole,
      keyReady: keyReady,
      keyChanged: keyChanged,
    );

    final restrictionMessage = (!conv.isGroup &&
            (conv.otherUser?.isDeleted ?? false))
        ? kDeletedAccountLock
        : isLeft
        ? "You can't send messages to this group because you're no longer a member."
        : (!keyReady
              ? (blockedBy != null
                    ? "Check ${blockedBy.displayName}'s new security code "
                          'to send here.'
                    : kWaitingForAdminUpdate)
              : chainFork
              ? kChainForkNotice
              : null);

    return PopScope(
      // Known before a back swipe starts, or the page can't follow the finger.
      canPop: !_selectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          // Already closing; the presence write is queued (it took ~10 s to
          // answer on bad mobile data, and back looked dead until it did).
          unawaited(_pres.leaveChat(_cid));
        } else if (_selectionMode) {
          _exitSelection();
        }
      },
      child: Stack(children: [Positioned.fill(child: ChatLookScope(
        // Search shows everything: you open it on purpose.
        look: look == null || _searchActive
            ? (
                times: times,
                hidden: false,
                colour: look?.colour ?? ChatColour.marigold,
              )
            : look,
        child: Scaffold(
        backgroundColor: context.t.bg,
        resizeToAvoidBottomInset: true,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                children: [
                  // Under the top row and its notices: the list has that much
                  // room above its first message, and everything in it that
                  // asks for the free part of the screen finds it.
                  Positioned.fill(
                    child: Semantics(
                      container: true,
                      explicitChildNodes: true,
                      sortKey: const OrdinalSortKey(1),
                      child: ValueListenableBuilder(
                        valueListenable: _topRoom,
                        builder: (context, room, list) => MediaQuery(
                          data: MediaQuery.of(context).copyWith(
                            padding: MediaQuery.paddingOf(context).copyWith(
                              top: room,
                            ),
                          ),
                          child: list!,
                        ),
                        // F: content fades in over 150 ms (none under reduced
                        // motion).
                        child: AnimatedSwitcher(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : WarmPopTokens.motionFast,
                    // Until the chat knows whether it hides its messages, it
                    // shows none.
                    child: (look == null
                        ? const AsyncLoading<List<Message>>()
                        : messagesAsync).when(
                    loading: () => const _ChatLoadingState(),
                    error: (e, _) => ChatLoadError(
                      onRetry: () => ref.invalidate(messagesProvider(_cid)),
                    ),
                    data: (_) => _ChatEmptyFade(
                      empty: items.isEmpty,
                      emptyState: (hops) => _ChatEmptyState(
                        displayName: conv.displayName,
                        hidden: ref
                            .watch(undecryptableCountProvider(_cid))
                            .value,
                        hops: hops,
                      ),
                      child: items.isEmpty
                        ? const SizedBox.shrink()
                        : _searchActive &&
                              _searchCtrl.text.trim().isNotEmpty &&
                              _searchPending &&
                              _matchItemIndices.isEmpty &&
                              (_searchSlow || _foundNothing)
                        ? _SearchBusyState(query: _searchCtrl.text.trim())
                        : _searchActive &&
                              _searchCtrl.text.trim().isNotEmpty &&
                              !_searchPending &&
                              _matchItemIndices.isEmpty
                        ? _SearchEmptyState(
                            query: _searchCtrl.text.trim(),
                          )
                        : _selectionGestures(AnimatedOpacity(
                          opacity: _hopping ? 0 : 1,
                          duration: _hopping
                              ? Duration.zero
                              : motionOf(context, WarmPopTokens.motionFast),
                          child: NotificationListener<ScrollEndNotification>(
                            onNotification: _onScrollEnd,
                            child: _ChatList(
                            key: _listKey,
                            controller: _scrollCtrl,
                            start: _start,
                            anchor: _anchorAt,
                            count: items.length,
                            itemBuilder: (_, i) {
                              final item = items[i];

                              if (item is _DateItem) {
                                return _DateSeparator(date: item.date);
                              }
                              if (item is _HistoryEndItem) {
                                return const _HistoryEndMarker();
                              }

                              final msgItem = item as _MsgItem;
                              final msg = msgItem.msg;
                              final isMine = msg.senderId == myId;

                              if (conv.isGroup &&
                                  !isMine &&
                                  !_senderNameCache.containsKey(msg.senderId)) {
                                ref
                                    .read(appDatabaseProvider)
                                    .usersDao
                                    .getUserById(msg.senderId)
                                    .then((u) {
                                      if (u != null && mounted) {
                                        setState(
                                          () => _senderNameCache[msg.senderId] =
                                              u.displayName,
                                        );
                                      }
                                    });
                              }

                              final isMatch = _matchItemIndices.contains(i);
                              final isCurrent =
                                  _matchItemIndices.isNotEmpty &&
                                  _matchIndex < _matchItemIndices.length &&
                                  _items[_matchItemIndices[_matchIndex]] ==
                                      item;

                              final album = msgItem.album;
                              final senderName = conv.isGroup
                                  ? (_senderNameCache[msg.senderId] ??
                                        'Unknown')
                                  : (conv.otherUser?.displayName ?? 'Unknown');
                              final query =
                                  _searchActive &&
                                      _searchCtrl.text.trim().isNotEmpty
                                  ? _searchCtrl.text
                                  : null;
                              final flash = msgItem.rows.any(
                                (r) => r.localId == _flashMessageId,
                              );
                              final jump = _albumJump(album);
                              final selected = _isSelected(msgItem);
                              final motion = _entrances.take(msg.localId);
                              final flight = _entrances.takeFlight(
                                msg.localId,
                              );
                              // F3 D6: a "security code changed" line opens
                              // the code screen.
                              final kcUser = keyChangeLineUserId(msg.localId);

                              // The same widget as last time while nothing
                              // this row shows has changed: the header (typing,
                              // presence) redraws without the bubbles. A row
                              // with an entrance isn't kept, or scrolling back
                              // to it would play that again.
                              final shows = (
                                (msg, isMine, conv.isGroup, senderName),
                                (msgItem.runStart, msgItem.runEnd),
                                (msgItem.streakStart, isMatch, isCurrent),
                                (query, jump, flash ? _flashGeneration : null),
                                (selected, _selectionMode),
                              );
                              final keep =
                                  motion == null &&
                                  flight == null &&
                                  kcUser == null &&
                                  !msgItem.leaving;
                              final last = _rows[msg.localId];
                              if (keep &&
                                  last != null &&
                                  last.$1 == shows &&
                                  listEquals(last.$2, album)) {
                                return last.$3;
                              }

                              final row = KeyedSubtree(
                                key: msgItem.key,
                                child: BubbleEntrance(
                                  motion: motion,
                                  // The time line shows once per run, under
                                  // its last bubble (with times on: always).
                                  takenOver:
                                      msgItem.runStart ||
                                          !msgItem.runEnd ||
                                          times
                                      ? 0
                                      : ChatBubbleGeometry.metaHeight(context),
                                  held: isMine ? _entrances.held : null,
                                  flight: flight,
                                  snap: _entrances.snap,
                                  leaving: msgItem.leaving,
                                  onLeft: () => _dropLeaving(msg.localId),
                                  child: _HighlightWrapper(
                                  active: isMatch,
                                  current: isCurrent,
                                  flash: flash,
                                  flashToken: _flashGeneration,
                                  child: HoldToRead(child: MessageBubble(
                                    message: msg,
                                    isMine: isMine,
                                    isGroup: conv.isGroup,
                                    runStart: msgItem.runStart,
                                    runEnd: msgItem.runEnd,
                                    streakStart: msgItem.streakStart,
                                    searchQuery: query,
                                    searchCurrent: isCurrent,
                                    album: album,
                                    albumJump: jump,
                                    onOpenAlbum: (tile) {
                                      if (album == null || album.isEmpty) {
                                        return;
                                      }
                                      final page = AlbumScreen(
                                        conversationId: _cid,
                                        albumId: album.first.albumId!,
                                        senderName: senderName,
                                        timestamp: msg.createdAt,
                                        initialIndex: tile,
                                      );
                                      Navigator.of(context).push(
                                        KbPageRoute<void>(builder: (_) => page),
                                      );
                                    },
                                    selected: selected,
                                    selecting: _selectionMode,
                                    // F1: an album selects as one unit.
                                    onSelect: _selectionMode
                                        ? () => _toggle(msgItem)
                                        : () => _enterSelection(msgItem),
                                    senderName: senderName,
                                    onReply: () =>
                                        ref.read(replyProvider(_cid).notifier).state =
                                            msg,
                                    onReplyTap: msg.replyToId != null
                                        ? () {
                                            // Read at the tap: older rows may
                                            // have loaded since.
                                            final orig = (ref
                                                        .read(
                                                          messagesProvider(_cid),
                                                        )
                                                        .valueOrNull ??
                                                    const <Message>[])
                                                .where(
                                                  (m) =>
                                                      m.serverId ==
                                                      msg.replyToId,
                                                )
                                                .firstOrNull;
                                            if (orig != null) {
                                              unawaited(_jumpToMessage(orig));
                                            }
                                          }
                                        : null,
                                  )),
                                ),
                                ),
                              );
                              if (kcUser != null) {
                                return _keyChangeLineTap(
                                  row,
                                  msg.localId,
                                  kcUser,
                                  conv,
                                  members,
                                );
                              }
                              // B5: system rows carry no tag, so taps and
                              // ranges skip them.
                              final Widget tagged =
                                  msg.type == 'system' || msgItem.leaving
                                  ? row
                                  : MetaData(
                                      metaData: _RowTag(msg.localId),
                                      behavior: HitTestBehavior.opaque,
                                      child: row,
                                    );
                              if (keep) {
                                _rows[msg.localId] = (shows, album, tagged);
                              }
                              return tagged;
                            },
                          )))),
                    ),
                  ),
                        ),
                      ),
                    ),
                  ),
                  if (!_searchActive) BottomFade(controller: _scrollCtrl),
                  // C7: fades and scales in; hidden, it takes no taps.
                  Positioned(
                    right: 12,
                    bottom: 12,
                    child: IgnorePointer(
                      ignoring: _searchActive || !_showScrollToLatest,
                      child: AnimatedOpacity(
                        opacity: !_searchActive && _showScrollToLatest ? 1 : 0,
                        duration: motionOf(context, WarmPopTokens.motionFast),
                        curve: WarmPopTokens.curveEnter,
                        child: AnimatedScale(
                          scale: !_searchActive && _showScrollToLatest ? 1 : 0.9,
                          duration: motionOf(context, WarmPopTokens.motionFast),
                          curve: WarmPopTokens.curveEnter,
                      child: _ScrollLatestButton(
                        unreadCount: _newBelow > 0 ? _newBelow : conv.unreadCount,
                        onPressed: _goToLatest,
                      ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    // A layer of its own: scrolling doesn't draw it again.
                    child: RepaintBoundary(
                      child: Semantics(
                        container: true,
                        explicitChildNodes: true,
                        sortKey: const OrdinalSortKey(0),
                        child: MeasureHeight(
                          onHeight: (height) => _topRoom.value = height,
                          child: TopFade(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                MeasureHeight(
                                  onHeight: (height) => _rowHeight.value = height,
                                  child: SafeArea(
                                  bottom: false,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 12),
                                    child: AnimatedSwitcher(
                                      // A5: reduced motion → no fade.
                                      duration: motionOf(context, WarmPopTokens.motionFast),
                                      // The rows can differ in height at large text; their
                                      // buttons stay where they are.
                                      layoutBuilder: (current, previous) => Stack(
                                        alignment: Alignment.topCenter,
                                        children: [...previous, ?current],
                                      ),
                                      child: KeyedSubtree(
                                        key: ValueKey((_selectionMode, _searchActive)),
                                        child: _selectionMode
                                            ? _selectionBar(myId: myId, isLeft: isLeft)
                                            : _searchActive
                                            ? _searchBar(context, messages)
                                            : _mainBar(context, conv, presence, memberCount),
                                      ),
                                    ),
                                  ),
                                  ),
                                ),

                                // First: a notice that comes and goes never
                                // moves it.
                                if (!_searchActive)
                                  PinnedMessageBanner(
                                    conversationId: _cid,
                                    onTap: (m) => unawaited(_jumpToMessage(m)),
                                  ),

                                if (_loadingMore)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(WarmPopTokens.radiusSm),
                                      child: LinearProgressIndicator(
                                        minHeight: 3,
                                        color: context.t.accent,
                                        backgroundColor: context.t.surface2,
                                      ),
                                    ),
                                  ),

                                if (_historyLoadFailed && !_loadingMore)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                                    child: FloatingSurface(
                                      radius: WarmPopTokens.radiusMd,
                                      child: HistoryLoadFailedRow(
                                        online: isOnline,
                                        onRetry: _loadMore,
                                      ),
                                    ),
                                  ),

                                // F3 C3: a member's new code blocks them (I'm admin) or me.
                                // D8: fades in when it arrives, never at first paint.
                                AnimatedSwitcher(
                                  duration: motionOf(context, WarmPopTokens.motionEnter),
                                  reverseDuration: motionOf(context, WarmPopTokens.motionExit),
                                  switchInCurve: WarmPopTokens.curveEnter,
                                  switchOutCurve: WarmPopTokens.curveExit.flipped,
                                  child: (bannerUser == null || _searchActive)
                                      ? const SizedBox.shrink()
                                      : Padding(
                                    key: ValueKey('key-change-banner-${bannerUser.id}'),
                                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                                    child: StatusBanner(
                                      key: const ValueKey('key-change-banner'),
                                      leading: Icon(
                                        AppIcons.shield,
                                        size: 18,
                                        color: context.t.accentText,
                                      ),
                                      message: blockedBy != null
                                          ? "${bannerUser.displayName}'s security code changed. "
                                                'Check it to keep chatting here.'
                                          : "${bannerUser.displayName}'s security code changed. "
                                                "They can't read new messages here until you "
                                                'check it.',
                                      actionLabel: 'Check',
                                      onAction: () => unawaited(
                                        openSecurityCode(
                                          context,
                                          userId: bannerUser.id,
                                          name: bannerUser.displayName,
                                          avatarUrl: bannerUser.avatarUrl,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // F3 D8: the card and the composer cross-fade when the code
            // changes or is accepted; nothing animates at first paint.
            if (!_searchActive)
              ComposerSpace(held: _entrances.held, child: AnimatedSwitcher(
                duration: motionOf(context, WarmPopTokens.motionEnter),
                reverseDuration: motionOf(context, WarmPopTokens.motionExit),
                switchInCurve: WarmPopTokens.curveEnter,
                switchOutCurve: WarmPopTokens.curveExit.flipped,
                child: keyChanged && otherUserId != null
                    ? KeyChangeCard(
                key: const ValueKey('key-change-slot'),
                name: conv.displayName,
                onCompare: () => unawaited(
                  openSecurityCode(
                    context,
                    userId: otherUserId,
                    name: conv.displayName,
                    avatarUrl: conv.otherUser?.avatarUrl,
                  ),
                ),
                onAccept: () => unawaited(
                  confirmAndAcceptKey(
                    context,
                    ref,
                    userId: otherUserId,
                    name: conv.displayName,
                  ),
                ),
              )
                    : blockedText != null
                    ? BlockedComposer(
                key: const ValueKey('blocked-composer-slot'),
                text: blockedText,
                onTap: () => unawaited(
                  openSecurityCode(
                    context,
                    userId: otherUserId!,
                    name: conv.displayName,
                    avatarUrl: conv.otherUser?.avatarUrl,
                  ),
                ),
              )
                    : MessageInput(
                key: const ValueKey('composer-slot'),
                conversationId: _cid,
                isLoading: isSending,
                canSendMessages: canSend,
                restrictionMessage: restrictionMessage,
                replySenderName: activeReply == null
                    ? null
                    : activeReply.senderId == myId
                    ? 'You'
                    : (conv.isGroup
                          ? (_senderNameCache[activeReply.senderId] ?? 'them')
                          : conv.displayName),
                onTyping: () => _pres.onTyping(_cid),
                // C1: a short text, a voice note or a sticker grows from the
                // composer; text over 4 lines rises.
                onSendFlight: (text, from) {
                  if (text == null) {
                    return _entrances.sending(SendFlight(null, from));
                  }
                  final lines =
                      (TextPainter(
                              text: TextSpan(
                                text: text,
                                style: const TextStyle(
                                  fontSize: AppType.body,
                                  height: 22 / AppType.body,
                                ),
                              ),
                              textDirection: Directionality.of(context),
                              textScaler: MediaQuery.textScalerOf(context),
                            )..layout(
                              maxWidth: ChatBubbleGeometry.maxWidth(context) - 24,
                            ))
                          .computeLineMetrics()
                          .length;
                  final flight = lines <= 4 ? SendFlight(text, from) : null;
                  _entrances.sending(flight);
                  flight?.wait(context);
                },
                onSend: (text) {
                  final reply = ref.read(replyProvider(_cid));
                  // P7 (spec §3): the reply PREVIEW is no longer computed
                  // here and never reaches the repository — the quote
                  // derives from the parent row at render time and the
                  // drain derives the server-bound copy from the same row.
                  return ref
                      .read(sendMessageProvider.notifier)
                      .send(
                        conversationId: _cid,
                        text: text,
                        replyToLocalId: reply?.localId,
                      );
                },
              ),
              )),
          ],
        ),
      ))),
      Positioned.fill(
        child: ChatCapybara(
          chatId: _cid,
          rowHeight: _rowHeight,
          shown: !_searchActive && !_selectionMode,
          friendTyping: presence?.isTyping ?? false,
          onRetry: () => ref.invalidate(messagesProvider(_cid)),
          onShow: (id) => unawaited(_jumpFromHome(id)),
        ),
      ),
      ]),
    );
  }

  // ── App bars ──────────────────────────────────────────────────────────

  /// Back, the name (it opens the page with everything about this chat) and
  /// the capybara. The buttons keep their place at the top while the name
  /// grows with the text.
  Widget _mainBar(
    BuildContext context,
    Conversation conv,
    OtherUserPresence? presence,
    int memberCount,
  ) {
    final t = context.t;
    // From 150 % text the picture steps aside, so the name has the room.
    final large = MediaQuery.textScalerOf(context).scale(10) >= 15;
    final status = TextStyle(fontSize: AppType.caption1, color: t.inkSoft);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: FloatingBack(
            // The page's PopScope tells the server.
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        const SizedBox(width: kFloatingGap),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Align(
              alignment: AlignmentDirectional.topStart,
              heightFactor: 1,
              child: FloatingSurface(
                key: _titleKey,
                child: Semantics(
                  button: true,
                  label: conv.isGroup ? 'Open group info' : 'Open profile',
                  child: InkWell(
                    onTap: () => _openConversationInfo(conv),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: kFloatingSize,
                      ),
                      child: Padding(
                        padding: EdgeInsetsDirectional.fromSTEB(
                          large ? 16 : 6,
                          5,
                          large ? 14 : 16,
                          5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (!large) ...[
                              _titlePicture(context, conv),
                              const SizedBox(width: 10),
                            ],
                            Flexible(
                              // The longest status: a new one never moves the
                              // pill's edge.
                              child: KeepRoom(
                                texts: [if (!conv.isGroup) 'Last seen just now'],
                                style: status,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      conv.displayName,
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: AppType.body,
                                        fontWeight: FontWeight.w600,
                                        color: t.ink,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    if (conv.isGroup)
                                      Text(
                                        '$memberCount member${memberCount == 1 ? '' : 's'}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: status,
                                      )
                                    else if (presence != null)
                                      ChatPresenceSubtitle(presence: presence),
                                  ],
                                ),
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
        ),
        const SizedBox(width: kFloatingGap),
        // [ChatCapybara]'s place, in the layer above.
        const SizedBox.square(dimension: kChatCapySize),
      ],
    );
  }

  /// The same disc as the Home row (colour, initials).
  Widget _titlePicture(BuildContext context, Conversation conv) {
    final disc = AppAvatar(
      radius: 18,
      url: conv.isGroup ? conv.iconUrl : conv.avatarUrl,
      initials: nameInitials(conv.displayName),
    );
    if (!conv.isGroup) return disc;
    return Stack(
      children: [
        disc,
        Positioned(
          bottom: 0,
          right: 0,
          child: Container(
            padding: const EdgeInsets.all(1.5),
            decoration: BoxDecoration(
              color: context.t.surface,
              shape: BoxShape.circle,
            ),
            child: Icon(AppIcons.groupOn, size: 10, color: context.t.accent),
          ),
        ),
      ],
    );
  }

  Widget _selectionBar({required String myId, required bool isLeft}) {
    final rows = _selectedRows();
    final starrable = [
      for (final m in rows)
        if (!m.isDeletedForEveryone) m,
    ];
    return SelectionBar(
      count: rows.length,
      onExit: _exitSelection,
      onCopy: _copySelected,
      canCopy: rows.any(_copyable),
      starState: starrable.isNotEmpty && starrable.every((m) => m.isStarred),
      onStar: _starSelected,
      canStar: starrable.isNotEmpty,
      onForward: _forwardSelected,
      canForward: rows.any(forwardable),
      onDelete: () => _deleteSelected(myId: myId, isLeft: isLeft),
    );
  }

  /// B1–B3: while selecting, a tap toggles the row under it (the whole row
  /// width) and a long-press toggles and drags a range.
  Widget _selectionGestures(Widget list) => GestureDetector(
    excludeFromSemantics: true, // each row is its own button (G1)
    onTapUp: _selectionMode ? _tapRow : null,
    onLongPressStart: _selectionMode ? _startDrag : null,
    onLongPressMoveUpdate: _selectionMode
        ? (d) => _moveDrag(d.globalPosition)
        : null,
    onLongPressEnd: _selectionMode ? (_) => _endDrag() : null,
    // A cancelled touch (app backgrounded) never sends an end.
    onLongPressCancel: _selectionMode ? _endDrag : null,
    child: list,
  );

  /// F3 D6: wraps a key-change line so a tap opens that contact's code.
  Widget _keyChangeLineTap(
    Widget row,
    String localId,
    String userId,
    Conversation conv,
    List<User> members,
  ) {
    final member = members.where((m) => m.id == userId).firstOrNull;
    final name =
        member?.displayName ??
        (conv.isGroup ? 'Contact' : conv.displayName);
    // One node: the bubble row's own "From You … Time" label must not wrap it.
    return Semantics(
      button: true,
      excludeSemantics: true,
      label: keyChangeLineTextFor(localId, name),
      child: GestureDetector(
        key: ValueKey('key-change-line-$userId'),
        behavior: HitTestBehavior.opaque,
        onTap: () => unawaited(
          openSecurityCode(
            context,
            userId: userId,
            name: name,
            avatarUrl: member?.avatarUrl ?? conv.otherUser?.avatarUrl,
          ),
        ),
        child: row,
      ),
    );
  }

  /// The page grows out of the name in the top bar, and goes back into it.
  void _openConversationInfo(Conversation conv) {
    final other = conv.otherUser;
    if (!conv.isGroup && other == null) return;
    final title = _titleKey.currentContext;
    Navigator.of(context).push(
      KbPageRoute<void>(
        from: title == null ? null : rectOnScreen(title),
        builder: (_) => conv.isGroup
            ? GroupSettingsScreen(conversation: conv)
            : ViewProfileScreen(user: other!, conversation: conv),
      ),
    );
  }

  /// Back keeps its place and closes the search; the field takes the name's.
  Widget _searchBar(BuildContext context, List<Message> messages) {
    final t = context.t;
    Widget step(String tooltip, IconData icon, VoidCallback go) => IconButton(
      tooltip: tooltip,
      color: t.inkSoft,
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      icon: Icon(icon),
      onPressed: _matchItemIndices.isNotEmpty ? go : null,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FloatingButton(
            tooltip: 'Close search',
            icon: AppIcons.back,
            onPressed: _closeSearch,
          ),
          const SizedBox(width: kFloatingGap),
          Expanded(
            child: FloatingSurface(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: kFloatingSize),
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(start: 16, end: 14),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _searchCtrl,
                          autofocus: true,
                          cursorColor: t.accent,
                          style: TextStyle(color: t.ink),
                          decoration: InputDecoration(
                            hintText: 'Search in this chat…',
                            hintMaxLines: 1,
                            hintStyle: TextStyle(color: t.inkFaint),
                            border: InputBorder.none,
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                              vertical: 12,
                            ),
                          ),
                          onChanged: (q) => _onSearchChanged(q, messages),
                          onSubmitted: (_) => _nextMatch(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        // §H: never 0/0 for a search that hasn't answered yet.
                        _searchPending
                            ? '…'
                            : '${_matchItemIndices.isEmpty ? 0 : _matchIndex + 1}/${_matchItemIndices.length}',
                        style: TextStyle(
                          fontSize: AppType.footnote,
                          color: t.inkSoft,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: kFloatingGap),
          FloatingSurface(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Matches run newest-first (index 0 = bottom), so "next" is
                // the older one above: up steps back in time, down forward.
                step('Older match', AppIcons.chevronUp, _nextMatch),
                step('Newer match', AppIcons.chevronDown, _prevMatch),
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _closeSearch() {
    setState(() {
      _searchActive = false;
      _matchItemIndices = [];
      _matchIndex = 0;
      _searchPending = false;
      _foundNothing = false;
      _searchSlow = false;
      _searchSlowTimer?.cancel();
      _searchCtrl.clear();
    });
  }

}

/// F / R11: the chat's placeholder in the real shapes (B1 corners, A sizes,
/// own side in bubbleMine), breathing on one clock after 300 ms.
class _ChatLoadingState extends StatelessWidget {
  const _ChatLoadingState();

  @override
  Widget build(BuildContext context) {
    final w = MediaQuery.sizeOf(context).width;
    final text = ChatBubbleGeometry.textMaxWidth(w);
    final media = ChatBubbleGeometry.attachmentWidth(w);
    return SkeletonGroup(
      child: ListView(
        key: const ValueKey('chat-loading'),
        padding: EdgeInsets.only(
          top: MediaQuery.paddingOf(context).top,
          bottom: 8,
        ),
        physics: const NeverScrollableScrollPhysics(),
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: Center(
              child: Skeleton(
                width: 72,
                height: 22,
                radius: WarmPopTokens.radiusPill,
              ),
            ),
          ),
          _ChatSkeletonBubble(isMine: false, runStart: true, width: text * 0.62),
          _ChatSkeletonBubble(isMine: false, runStart: false, width: text * 0.45),
          _ChatSkeletonBubble(isMine: true, runStart: true, width: text * 0.5),
          _ChatSkeletonBubble(
            isMine: true,
            runStart: false,
            width: text * 0.78,
            height: 58,
          ),
          _ChatSkeletonBubble(
            isMine: false,
            runStart: true,
            width: media,
            height: ChatBubbleGeometry.mediaHeight(media, 4 / 3),
          ),
          _ChatSkeletonBubble(isMine: true, runStart: true, width: text * 0.4),
        ],
      ),
    );
  }
}

class _ChatSkeletonBubble extends StatelessWidget {
  const _ChatSkeletonBubble({
    required this.isMine,
    required this.runStart,
    required this.width,
    this.height = 38,
  });

  final bool isMine;
  final bool runStart;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: ChatBubbleGeometry.margin(isMine: isMine).copyWith(
        top: runStart ? ChatBubbleGeometry.newRunGap : ChatBubbleGeometry.runGap,
      ),
      child: Align(
        alignment: isMine ? Alignment.centerRight : Alignment.centerLeft,
        child: Skeleton(
          width: width,
          height: height,
          color: isMine
              ? ChatBubbleFrame.ownFill(context)
              : context.t.surface2,
          borderRadius: ChatBubbleGeometry.radius(
            isMine: isMine,
            runStart: runStart,
          ),
        ),
      ),
    );
  }
}

class ChatLoadError extends StatelessWidget {
  const ChatLoadError({super.key, required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        margin: const EdgeInsets.all(16),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: context.t.error.withValues(alpha: 0.08),
          border: Border.all(color: context.t.error.withValues(alpha: 0.40)),
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Center(child: Capy(CapyAct.worried, size: 72)),
              const SizedBox(height: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    AppIcons.warning,
                    color: context.t.error,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      "Couldn't load this chat.",
                      textAlign: TextAlign.center,
                      style: TextStyle(color: context.t.ink, fontSize: AppType.footnote),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.center,
                child: TextButton(
                  onPressed: onRetry,
                  child: const Text('Retry'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// An older history page failed to load. Retry refetches the same page;
/// offline it dims (38%) with the shared hint instead of firing a doomed call.
class HistoryLoadFailedRow extends StatelessWidget {
  const HistoryLoadFailedRow({
    super.key,
    required this.online,
    required this.onRetry,
  });

  final bool online;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final caption = TextStyle(color: context.t.inkSoft, fontSize: AppType.caption1);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text("Couldn't load older messages.", style: caption),
          Opacity(
            opacity: online ? 1 : .38,
            child: TextButton(
              onPressed: online ? onRetry : null,
              child: const Text('Retry'),
            ),
          ),
          if (!online) Text(kOfflineActionHint, style: caption),
        ],
      ),
    );
  }
}

/// Empty chat, or history this device can no longer decrypt.
///
/// C4 (a): when the first message lands in an empty chat, the empty state
/// stays on top for 400 ms, fading out while its capybara hops once.
class _ChatEmptyFade extends StatefulWidget {
  const _ChatEmptyFade({
    required this.empty,
    required this.emptyState,
    required this.child,
  });

  final bool empty;
  final Widget Function(int hops) emptyState;
  final Widget child;

  @override
  State<_ChatEmptyFade> createState() => _ChatEmptyFadeState();
}

class _ChatEmptyFadeState extends State<_ChatEmptyFade>
    with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: WarmPopTokens.motionSlow,
    value: widget.empty ? 1 : 0,
  );

  @override
  void didUpdateWidget(_ChatEmptyFade old) {
    super.didUpdateWidget(old);
    if (old.empty && !widget.empty) {
      _fade.duration = MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : WarmPopTokens.motionSlow;
      _fade.reverse(from: 1);
    } else if (widget.empty) {
      _fade.value = 1;
    }
  }

  @override
  void dispose() {
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _fade,
      child: widget.emptyState(widget.empty ? 0 : 1),
      builder: (context, empty) => Stack(
        fit: StackFit.expand,
        children: [
          KeyedSubtree(key: const ValueKey('chat-list'), child: widget.child),
          if (widget.empty || _fade.value > 0)
            KeyedSubtree(
              key: const ValueKey('chat-empty'),
              child: IgnorePointer(
                ignoring: !widget.empty,
                child: Opacity(opacity: _fade.value, child: empty),
              ),
            ),
        ],
      ),
    );
  }
}

/// An empty list used to render "Say hello" unconditionally, which is wrong for
/// a conversation whose rows are all `pending`/`key_missing` (backlog §170):
/// those rows are hidden by design — ciphertext must never reach a bubble — so
/// a group with 75 unrecoverable rows looked brand-new. [hidden] > 0 means
/// "history exists but cannot be decrypted", which is the honest copy.
class _ChatEmptyState extends StatelessWidget {
  const _ChatEmptyState({
    required this.displayName,
    this.hidden,
    this.hops = 0,
  });

  final String displayName;
  final int? hidden;
  final int hops;

  @override
  Widget build(BuildContext context) {
    if (chatEmptyKind(hidden) == ChatEmptyKind.undecryptable) {
      return EmptyState(
        title: kOlderLockedTitle,
        subtitle: kOlderLockedBody,
        act: CapyAct.worried,
      );
    }
    return EmptyState(
      title: 'Say hello to $displayName',
      subtitle:
          'Messages here are end-to-end encrypted. Nobody else can read them.',
      act: CapyAct.wave,
      hops: hops,
      speaks: true,
    );
  }
}

class _SearchBusyState extends StatelessWidget {
  const _SearchBusyState({required this.query});

  final String query;

  @override
  Widget build(BuildContext context) => EmptyState(
    title: 'Searching…',
    subtitle: 'Looking for “$query”.',
    act: CapyAct.search,
  );
}

class _SearchEmptyState extends StatelessWidget {
  const _SearchEmptyState({required this.query});

  final String query;

  @override
  Widget build(BuildContext context) => EmptyState(
    title: 'Nothing found',
    subtitle: 'No messages match “$query”.',
    act: CapyAct.rest,
  );
}

class ChatPresenceSubtitle extends StatelessWidget {
  const ChatPresenceSubtitle({super.key, required this.presence});

  final OtherUserPresence presence;

  @override
  Widget build(BuildContext context) {
    if (presence.isTyping) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _TypingDots(color: context.t.info),
          const SizedBox(width: 4),
          Text(
            'typing…',
            style: TextStyle(fontSize: AppType.caption1, color: context.t.info),
          ),
        ],
      );
    }
    if (presence.isOnline) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: context.t.success,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            'Online',
            style: TextStyle(fontSize: AppType.caption1, color: context.t.success),
          ),
        ],
      );
    }
    return Text(
      presence.statusLabel,
      style: TextStyle(fontSize: AppType.caption1, color: context.t.inkSoft),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _TypingDots extends StatefulWidget {
  const _TypingDots({required this.color});

  final Color color;

  @override
  State<_TypingDots> createState() => _TypingDotsState();
}

class _TypingDotsState extends State<_TypingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200), // motion-allow: typing dots loop, out of scope
  )..repeat();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (_, __) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < 3; i++)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Opacity(
                opacity:
                    0.35 +
                    0.65 * ((1 + math.sin((_controller.value * 6.28) - i)) / 2),
                child: Container(
                  width: 3,
                  height: 3,
                  decoration: BoxDecoration(
                    color: widget.color,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ScrollLatestButton extends StatelessWidget {
  const _ScrollLatestButton({
    required this.unreadCount,
    required this.onPressed,
  });

  final int unreadCount;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Semantics(
          button: true,
          label: 'Scroll to latest messages',
          child: IconButton.filled(
            onPressed: onPressed,
            tooltip: 'Scroll to latest',
            style: IconButton.styleFrom(
              backgroundColor: context.t.surface2,
              foregroundColor: context.t.inkSoft,
              side: BorderSide(color: context.t.accent),
            ),
            icon: const Icon(AppIcons.chevronDown),
          ),
        ),
        if (unreadCount > 0)
          Positioned(
            right: -2,
            top: -2,
            child: PopOnChange(
              value: unreadCount,
              child: Container(
              constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
              padding: const EdgeInsets.symmetric(horizontal: 4),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: context.t.accent,
                borderRadius: BorderRadius.circular(WarmPopTokens.radiusPill),
                border: Border.all(color: context.t.bg, width: 2),
              ),
              child: Text(
                unreadCount > 99 ? '99+' : '$unreadCount',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: context.t.onAccent,
                  fontSize: AppType.caption2,
                  height: 14 / AppType.caption2,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            ),
          ),
      ],
    );
  }
}

class _HistoryEndMarker extends StatelessWidget {
  const _HistoryEndMarker();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
        decoration: BoxDecoration(
          color: context.t.surface2,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          'This is the beginning of your chat…',
          style: TextStyle(color: context.t.inkSoft, fontSize: AppType.caption2),
        ),
      ),
    );
  }
}

// ── Date separator ────────────────────────────────────────────────────────

class _DateSeparator extends StatelessWidget {
  const _DateSeparator({required this.date});
  final DateTime date;

  String _label() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final d = DateTime(date.year, date.month, date.day);
    if (d == today) return 'Today';
    if (d == today.subtract(const Duration(days: 1))) return 'Yesterday';
    return date.year == today.year
        ? DateFormat('d MMMM').format(date)
        : DateFormat('d MMMM y').format(date);
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        // C3: 16 above; the 12 below is the next run's own gap (C2).
        margin: const EdgeInsets.only(top: 16),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: context.t.surface2,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          _label(),
          style: TextStyle(fontSize: AppType.caption2, color: context.t.inkSoft),
        ),
      ),
    );
  }
}

// ── Search highlight wrapper ───────────────────────────────────────────────

/// The messages, newest at the bottom. Offset 0 is the start of row [anchor];
/// rows newer than it lie below that, so any row can be the start without the
/// ones before it being laid out.
class _ChatList extends StatelessWidget {
  const _ChatList({
    super.key,
    required this.controller,
    required this.start,
    required this.anchor,
    required this.count,
    required this.itemBuilder,
  });

  final ScrollController controller;

  /// Changes with each new [anchor], so no row is laid out only to be passed.
  final int start;
  final int anchor;
  final int count;
  final IndexedWidgetBuilder itemBuilder;

  static const _gap = 8.0;

  @override
  Widget build(BuildContext context) => CustomScrollView(
    controller: controller,
    reverse: true,
    center: ValueKey(('older', start)),
    slivers: [
      SliverPadding(
        key: ValueKey(('newer', start)),
        padding: EdgeInsets.only(bottom: anchor == 0 ? 0 : _gap),
        sliver: SliverList.builder(
          itemCount: anchor,
          itemBuilder: (context, i) => itemBuilder(context, anchor - 1 - i),
        ),
      ),
      SliverPadding(
        key: ValueKey(('older', start)),
        padding: EdgeInsets.only(
          top: _gap + MediaQuery.paddingOf(context).top,
          bottom: anchor == 0 ? _gap : 0,
        ),
        sliver: SliverList.builder(
          itemCount: count - anchor,
          itemBuilder: (context, i) => itemBuilder(context, anchor + i),
        ),
      ),
    ],
  );
}

class _HighlightWrapper extends StatefulWidget {
  const _HighlightWrapper({
    required this.child,
    required this.active,
    required this.current,
    required this.flash,
    required this.flashToken,
  });
  final Widget child;
  final bool active;
  final bool current;
  final bool flash;
  final int flashToken;

  @override
  State<_HighlightWrapper> createState() => _HighlightWrapperState();
}

class _HighlightWrapperState extends State<_HighlightWrapper>
    with SingleTickerProviderStateMixin {
  late final AnimationController _flashController = AnimationController(
    vsync: this,
    duration: WarmPopTokens.motionSlow,
    value: 0,
  );

  @override
  void didUpdateWidget(covariant _HighlightWrapper oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.flash && widget.flashToken != oldWidget.flashToken) {
      final reduceMotion =
          MediaQuery.maybeOf(context)?.disableAnimations ?? false;
      _flashController
        ..duration = reduceMotion
            ? WarmPopTokens.motionEnter
            : WarmPopTokens.motionSlow
        ..value = 1
        ..animateTo(0, curve: WarmPopTokens.curveEnter);
    }
  }

  @override
  void dispose() {
    _flashController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final persistent = widget.active
        ? context.t.accent.withValues(alpha: widget.current ? 0.20 : 0.05)
        : context.t.bg.withValues(alpha: 0);
    return AnimatedBuilder(
      animation: _flashController,
      builder: (_, child) => ColoredBox(
        color: Color.alphaBlend(
          context.t.accent.withValues(alpha: 0.26 * _flashController.value),
          persistent,
        ),
        child: child,
      ),
      child: widget.child,
    );
  }
}

// ── Presence stream provider ──────────────────────────────────────────────

final _presenceProvider = StreamProvider.autoDispose
    .family<OtherUserPresence, ({String userId, String convId})>((ref, args) {
      return ref
          .read(presenceServiceProvider)
          .watchPresence(args.userId, args.convId);
    });
