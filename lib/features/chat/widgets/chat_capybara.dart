import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/change_motion.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/widgets/menu_card.dart';
import '../../mascot/capy_face.dart';
import '../../mascot/chat_capy_state.dart';
import '../../mascot/offline_bath_banner.dart'
    show BathPhase, kBathSendingCap, nextBathPhase;
import '../providers/chat_look_provider.dart';
import '../providers/chat_offline_provider.dart';
import '../providers/outbox_status_provider.dart';

/// The capybara's place at the end of a chat's top row.
const double kChatCapySize = 56;

/// The room it keeps from the screen's edge, like the row.
const double _edge = 12;

/// C34: the capybara in a chat (docs/design/pages/chat-capybara.md): its
/// button, the words under it and its menu. It is a layer over the whole page
/// and keeps its own state, so a new face never builds the messages again.
class ChatCapybara extends ConsumerStatefulWidget {
  const ChatCapybara({
    super.key,
    required this.chatId,
    required this.rowHeight,
    required this.shown,
    required this.friendTyping,
    required this.onRetry,
    required this.onShow,
  });

  final String chatId;

  /// The lower edge of the top row, from the top of the screen. The words and
  /// the menu open under it.
  final ValueListenable<double> rowHeight;

  /// False while searching or selecting, which take its place.
  final bool shown;
  final bool friendTyping;
  final VoidCallback onRetry;

  /// Goes to the message with this id on the phone.
  final ValueChanged<String> onShow;

  @override
  ConsumerState<ChatCapybara> createState() => _ChatCapybaraState();
}

class _ChatCapybaraState extends ConsumerState<ChatCapybara>
    with TickerProviderStateMixin {
  static const _wordsStay = Duration(seconds: 5);
  static const _doneStays = Duration(seconds: 2);

  /// Someone who stops to think closes no eyes.
  static const _awakeAfterTyping = Duration(seconds: 10);

  late final _menu = PopSprings(vsync: this)..addStatusListener(_gone);
  late final _wordsIn = PopSprings(vsync: this)..addStatusListener(_gone);
  late final _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 500), // motion-allow: spec, one hop
  );

  BathPhase _phase = BathPhase.hidden;
  Timer? _phaseTimer, _wordsTimer, _typingTimer;
  bool _open = false, _picking = false, _awake = false;

  /// Within the seconds the words stay.
  bool _talking = false;

  /// What they last said; they keep it while they fold away.
  String _words = '';

  @override
  void initState() {
    super.initState();
    _awake = widget.friendTyping;
    if (ref.read(chatOfflineProvider)) {
      _phase = BathPhase.offline;
      WidgetsBinding.instance.addPostFrameCallback((_) => _sayOffline());
    }
  }

  @override
  void didUpdateWidget(ChatCapybara old) {
    super.didUpdateWidget(old);
    if (old.friendTyping != widget.friendTyping) {
      _typingTimer?.cancel();
      if (widget.friendTyping) {
        _awake = true;
      } else {
        _typingTimer = Timer(_awakeAfterTyping, () {
          if (mounted) setState(() => _awake = false);
        });
      }
    }
    if (old.shown != widget.shown) {
      if (!widget.shown) _wordsIn.value = 0;
      _syncWords();
    }
  }

  @override
  void dispose() {
    _phaseTimer?.cancel();
    _wordsTimer?.cancel();
    _typingTimer?.cancel();
    _menu.dispose();
    _wordsIn.dispose();
    _hop.dispose();
    super.dispose();
  }

  void _gone(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && mounted) setState(() {});
  }

  // ── What is going on ───────────────────────────────────────────────────

  ({int waiting, List<String> failed}) get _unsent =>
      ref.read(chatUnsentProvider(widget.chatId)).valueOrNull ??
      (waiting: 0, failed: const []);

  ChatCapyState get _state => chatCapyState(
    phase: _phase,
    waiting: _unsent.waiting,
    failed: _unsent.failed.length,
    messagesHidden: ref.read(chatLookProvider(widget.chatId))?.hidden ?? false,
    menuOpen: _open,
    friendTyping: _awake,
  );

  void _apply() {
    final next = nextBathPhase(
      _phase,
      online: !ref.read(chatOfflineProvider),
      queued: _unsent.waiting,
    );
    if (next != _phase) _to(next);
  }

  void _to(BathPhase phase) {
    if (!mounted) return;
    _phaseTimer?.cancel();
    setState(() => _phase = phase);
    switch (phase) {
      case BathPhase.offline:
        _sayOffline();
      case BathPhase.sending:
        _phaseTimer = Timer(kBathSendingCap, () => _to(BathPhase.hidden));
        _say(_wordsStay);
      case BathPhase.done:
        _phaseTimer = Timer(_doneStays, () => _to(BathPhase.hidden));
        _say(_doneStays);
        if (_moves && _unsent.failed.isEmpty) _hop.forward(from: 0);
      case BathPhase.hidden:
        _wordsTimer?.cancel();
        _talking = false;
        _syncWords();
    }
  }

  void _sayOffline() {
    if (mounted && ref.read(chatOfflineProvider.notifier).sayOnce()) {
      _say(_wordsStay);
    }
  }

  /// Shows the words of the state for [stay], and reads the state out.
  void _say(Duration stay) {
    if (_state.words == null) return;
    _announce();
    _wordsTimer?.cancel();
    _wordsTimer = Timer(stay, () {
      _talking = false;
      _syncWords();
    });
    _talking = true;
    _syncWords();
  }

  void _syncWords() {
    if (!mounted) return;
    final words = _state.words;
    final show = _talking && widget.shown && !_open && words != null;
    if (show) {
      _wordsIn.still = MediaQuery.disableAnimationsOf(context);
      setState(() => _words = words);
      _wordsIn.forward();
    } else if (!_wordsIn.isDismissed) {
      _wordsIn.reverse();
    }
  }

  void _announce() {
    if (!(ModalRoute.isCurrentOf(context) ?? true)) return;
    SemanticsService.sendAnnouncement(
      View.of(context),
      _state.spoken,
      Directionality.of(context),
    );
  }

  bool get _moves =>
      ref.read(capyInChatsProvider).valueOrNull == CapyInChats.moves &&
      !MediaQuery.disableAnimationsOf(context);

  // ── The menu ───────────────────────────────────────────────────────────

  void _openMenu() {
    _menu.still = MediaQuery.disableAnimationsOf(context);
    setState(() => _open = true);
    _menu.forward();
    _wordsTimer?.cancel();
    _talking = false;
    _syncWords();
  }

  void _close() {
    if (!_open) return;
    setState(() => _open = _picking = false);
    _menu.reverse();
  }

  void _save(Future<void> Function(ChatLookController look) write) {
    unawaited(
      write(ref.read(chatLookControllerProvider)).catchError((Object e) {
        debugPrint('[Chat look] write failed: $e');
        if (mounted) {
          showToast(context, "Couldn't change it. Try again.", error: true);
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(chatOfflineProvider, (_, _) => _apply());
    ref.listen(chatUnsentProvider(widget.chatId), (prev, next) {
      _apply();
      if (_talking) _syncWords(); // "Sending 2…"
      final before = prev?.valueOrNull?.failed.length;
      final failed = next.valueOrNull?.failed.length ?? 0;
      if (before != null && failed > before) _announce();
    });
    ref.watch(chatUnsentProvider(widget.chatId));
    final look = ref.watch(chatLookProvider(widget.chatId));
    final capy = ref.watch(capyInChatsProvider).valueOrNull;
    final state = _state;
    return PopScope(
      canPop: !_open,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _close();
      },
      child: RepaintBoundary(
        child: ValueListenableBuilder(
          valueListenable: widget.rowHeight,
          builder: (context, row, _) {
            final safe = MediaQuery.paddingOf(context);
            final left = _edge + safe.left, right = _edge + safe.right;
            final under =
                math.max(row, safe.top + kChatCapySize) + kFloatingGap;
            return Stack(
              children: [
                if (!_menu.isDismissed)
                  Positioned.fill(
                    key: const ValueKey('chat-capybara-dim-slot'),
                    child: _dim(context),
                  ),
                if (!_wordsIn.isDismissed && widget.shown)
                  Positioned(
                    key: const ValueKey('chat-capybara-words-slot'),
                    top: under,
                    left: left,
                    right: right,
                    child: _wordsCard(context),
                  ),
                if (!_menu.isDismissed)
                  Positioned(
                    key: const ValueKey('chat-capybara-menu-slot'),
                    top: under,
                    left: left,
                    right: right,
                    bottom: 16 + MediaQuery.viewInsetsOf(context).bottom,
                    child: Align(
                      alignment: Alignment.topRight,
                      child: IgnorePointer(
                        ignoring: !_open,
                        child: _menuCard(context, state, look),
                      ),
                    ),
                  ),
                // Keyed: what comes before it in the stack comes and goes.
                Positioned(
                  key: const ValueKey('chat-capybara-slot'),
                  top: safe.top,
                  right: right,
                  child: AnimatedSwitcher(
                    duration: motionOf(context, WarmPopTokens.motionFast),
                    child: widget.shown
                        ? _button(context, state, capy)
                        : const SizedBox.square(dimension: kChatCapySize),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _button(BuildContext context, ChatCapyState state, CapyInChats? capy) {
    final t = context.t;
    final moves = _moves;
    final sign = state.sign;
    return Semantics(
      key: const ValueKey('chat-capybara'),
      container: true,
      sortKey: const OrdinalSortKey(.5), // after the row, before the messages
      button: true,
      expanded: _open,
      label: 'Chat options',
      value: state.spoken,
      excludeSemantics: true,
      onTap: _open ? _close : _openMenu,
      // Held, it does nothing: later that opens its own page.
      child: GestureDetector(
        onLongPress: () {},
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            FloatingSurface(
              radius: WarmPopTokens.radiusPill,
              child: SizedBox.square(
                dimension: kChatCapySize,
                child: InkWell(
                  onTap: _open ? _close : _openMenu,
                  child: capy == CapyInChats.off
                      ? Icon(AppIcons.more, color: t.ink)
                      : null,
                ),
              ),
            ),
            if (capy != null && capy != CapyInChats.off)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: _hop,
                    builder: (context, child) => Transform.translate(
                      offset: Offset(0, -7 * _hopAt(_hop.value)),
                      child: child,
                    ),
                    child: ClipOval(child: CapyFace(state.face, moves: moves)),
                  ),
                ),
              ),
            if (sign != null)
              Positioned(
                right: -3,
                bottom: -2,
                child: IgnorePointer(
                  child: PopOnChange(
                    value: moves ? sign : null,
                    // Outside every card: it needs the app's font from here.
                    child: Material(
                      type: MaterialType.transparency,
                      child: CapySign(sign),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Up in the first third, then down.
  static double _hopAt(double t) => t < .35
      ? WarmPopTokens.curveEnter.transform(t / .35)
      : 1 - WarmPopTokens.curveMove.transform((t - .35) / .65);

  Widget _dim(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return IgnorePointer(
      ignoring: !_open,
      child: BlockSemantics(
        child: ExcludeSemantics(
          child: GestureDetector(
            key: const ValueKey('chat-capybara-dim'),
            behavior: HitTestBehavior.opaque,
            onTap: _close,
            child: FadeTransition(
              opacity: _menu,
              // Gone while a colour is chosen, so it shows its true colour.
              child: AnimatedOpacity(
                opacity: _picking ? 0 : 1,
                duration: motionOf(context, WarmPopTokens.motionFast),
                child: ColoredBox(
                  color: dark
                      ? WarmPopTokens.scrimSoftDark
                      : WarmPopTokens.scrimSoft,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Out of the capybara's middle, 28 dp from the card's right edge.
  static Alignment _origin(double width) =>
      Alignment(1 - 2 * (kChatCapySize / 2) / width, -1);

  Widget _wordsCard(BuildContext context) => IgnorePointer(
    // Read out once already ([_announce]).
    child: ExcludeSemantics(
      child: Align(
        alignment: Alignment.topRight,
        child: PopIn(
          animation: _wordsIn,
          origin: _origin(240),
          child: FloatingSurface(
            radius: WarmPopTokens.radiusBubble,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Text(
                _words,
                key: const ValueKey('chat-capybara-words'),
                style: TextStyle(
                  fontSize: AppType.subheadline,
                  height: 1.3,
                  color: context.t.ink,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _menuCard(BuildContext context, ChatCapyState state, ChatLook? look) {
    final large = MediaQuery.textScalerOf(context).scale(10) / 10;
    final width = math.min<double>(
      256 * math.max(1.0, large * .7),
      MediaQuery.sizeOf(context).width - 2 * _edge,
    );
    final line = state.line;
    return MenuCard(
      cardKey: const ValueKey('chat-capybara-menu'),
      animation: _menu,
      origin: _origin(width),
      padding: const EdgeInsets.all(4),
      radius: 22,
      children: [
        SizedBox(
          width: width - 8,
          child: Semantics(
            container: true,
            explicitChildNodes: true,
            sortKey: const OrdinalSortKey(1),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SwitchRow(
                  title: 'Message times',
                  on: look?.times ?? false,
                  onChanged: (on) =>
                      _save((look) => look.setTimes(widget.chatId, on)),
                ),
                _SwitchRow(
                  title: 'Hide messages',
                  detailWhenOn: 'Hold a message to read it',
                  on: look?.hidden ?? false,
                  onChanged: (on) =>
                      _save((look) => look.setHidden(widget.chatId, on)),
                ),
                _ColourRow(
                  colour: look?.colour ?? ChatColour.marigold,
                  picking: _picking,
                  onOpen: () => setState(() => _picking = true),
                  onPick: (colour) {
                    setState(() => _picking = false);
                    _save((look) => look.setColour(widget.chatId, colour));
                  },
                ),
              ],
            ),
          ),
        ),
        // Last, so no row above it ever moves; TalkBack reads it first.
        if (line != null)
          SizedBox(
            width: width - 8,
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              sortKey: const OrdinalSortKey(0),
              child: _StatusLine(
                line,
                onPressed: () {
                  _close();
                  switch (line.button) {
                    case ChatCapyButton.retry:
                      widget.onRetry();
                    case ChatCapyButton.show:
                      if (_unsent.failed.firstOrNull case final id?) {
                        widget.onShow(id);
                      }
                    case null:
                  }
                },
              ),
            ),
          ),
      ],
    );
  }
}

/// The number or the "!" at the capybara's lower edge.
const _rowPadding = EdgeInsets.symmetric(horizontal: 12, vertical: 4);
const _rowHeight = BoxConstraints(minHeight: 48);
final _rowCorners = BorderRadius.circular(18);

class _RowText extends StatelessWidget {
  const _RowText(this.title, [this.detail, this.soft]);

  final String title;
  final String? detail;

  /// The second line's grey, where the usual one is too weak.
  final Color? soft;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: AppType.body,
            height: 1.3,
            fontWeight: FontWeight.w500,
            color: t.ink,
          ),
        ),
        if (detail case final detail?)
          Text(
            detail,
            style: TextStyle(
              fontSize: AppType.footnote,
              height: 1.3,
              color: soft ?? t.inkSoft,
            ),
          ),
      ],
    );
  }
}

class _SwitchRow extends StatelessWidget {
  const _SwitchRow({
    required this.title,
    this.detailWhenOn,
    required this.on,
    required this.onChanged,
  });

  final String title;
  final String? detailWhenOn;
  final bool on;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: InkWell(
      borderRadius: _rowCorners,
      onTap: () => onChanged(!on),
      child: ConstrainedBox(
        constraints: _rowHeight,
        child: Padding(
          padding: _rowPadding,
          child: Row(
            children: [
              Expanded(
                child: Stack(
                  alignment: AlignmentDirectional.centerStart,
                  children: [
                    // Its room is there from the start, or the rows under it
                    // would move at large text.
                    if (detailWhenOn != null)
                      ExcludeSemantics(
                        child: Visibility.maintain(
                          visible: false,
                          child: _RowText(title, detailWhenOn),
                        ),
                      ),
                    _RowText(title, on ? detailWhenOn : null),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 42,
                height: 26,
                child: FittedBox(
                  child: Switch(
                    value: on,
                    onChanged: onChanged,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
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

/// One row that turns into the five colours and back, at the same height.
class _ColourRow extends StatelessWidget {
  const _ColourRow({
    required this.colour,
    required this.picking,
    required this.onOpen,
    required this.onPick,
  });

  final ChatColour colour;
  final bool picking;
  final VoidCallback onOpen;
  final ValueChanged<ChatColour> onPick;

  @override
  Widget build(BuildContext context) {
    final row = Semantics(
      button: true,
      value: colour.label,
      child: InkWell(
        borderRadius: _rowCorners,
        onTap: onOpen,
        child: ConstrainedBox(
          constraints: _rowHeight,
          child: Padding(
            padding: _rowPadding,
            child: Row(
              children: [
                const Expanded(child: _RowText('Chat colour')),
                const SizedBox(width: 10),
                _Dot(colour, size: 24),
              ],
            ),
          ),
        ),
      ),
    );
    return AnimatedSwitcher(
      duration: motionOf(context, WarmPopTokens.motionFast),
      child: !picking
          ? KeyedSubtree(key: const ValueKey(false), child: row)
          : Stack(
              key: const ValueKey(true),
              alignment: Alignment.center,
              children: [
                // As tall as the row, at any text size.
                ExcludeSemantics(
                  child: Visibility.maintain(visible: false, child: row),
                ),
                Row(
                  children: [
                    for (final c in ChatColour.values)
                      Expanded(
                        child: Semantics(
                          button: true,
                          inMutuallyExclusiveGroup: true,
                          checked: c == colour,
                          label: c.label,
                          child: InkResponse(
                            radius: 24,
                            onTap: () => onPick(c),
                            child: SizedBox(
                              height: 48,
                              child: Center(
                                child: _Dot(c, size: 32, chosen: c == colour),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.colour, {required this.size, this.chosen = false});

  final ChatColour colour;
  final double size;
  final bool chosen;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: colour.of(context),
        shape: BoxShape.circle,
        border: Border.all(
          color: chosen ? t.ink : t.inkFaint,
          width: chosen ? 2 : 1,
        ),
      ),
      child: chosen ? Icon(AppIcons.check, size: 16, color: t.ink) : null,
    );
  }
}

class _StatusLine extends StatelessWidget {
  const _StatusLine(this.line, {required this.onPressed});

  final ChatCapyLine line;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Container(
      margin: const EdgeInsets.only(top: 2),
      constraints: const BoxConstraints(minHeight: 52),
      padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 2, 6),
      decoration: BoxDecoration(
        color: t.accentSoft,
        borderRadius: _rowCorners,
      ),
      child: Row(
        children: [
          Expanded(
            child: MergeSemantics(
              child: _RowText(
                line.title,
                line.detail,
                Theme.of(context).brightness == Brightness.dark
                    ? WarmPopTokens.inkSoftOwnDark
                    : null,
              ),
            ),
          ),
          if (line.button case final button?)
            TextButton(
              onPressed: onPressed,
              style: TextButton.styleFrom(foregroundColor: t.accentText),
              child: Text(switch (button) {
                ChatCapyButton.retry => 'Retry',
                ChatCapyButton.show => 'Show',
              }),
            ),
        ],
      ),
    );
  }
}
