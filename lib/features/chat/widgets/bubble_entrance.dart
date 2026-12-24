import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../domain/entities/message.dart';
import 'expiry_badge.dart';

/// Motion C1–C3 / C10: how one chat row moves when it appears or leaves.
enum BubbleMotion {
  /// C1 (M-5 B): a short text, a voice note or a sticker grows out of the
  /// composer. Text morphs from the field's box; anything else (and an
  /// emoji-only text, which has no bubble fill) flies a snapshot of itself.
  grow,

  /// C1 simple: rise 12 dp, 0.96 → 1 from the bottom-right, fade in.
  send,

  /// C2: an incoming bubble, 8 dp from the bottom-left, 180 ms.
  arrive,
}

/// C1: the typed text (null for voice and stickers) and the composer
/// field's box at the frame of the tap.
class SendFlight {
  SendFlight(this.text, this.from);
  final String? text;
  final Rect from;
  OverlayEntry? _waiting;

  /// The field empties on the tap, and its bubble is in the list a moment
  /// later. Until it takes off, a line of text stays drawn where it was
  /// typed. Longer text wraps differently in the field: it only flies.
  void wait(BuildContext context) {
    final text = this.text;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (text == null || overlay == null) return;
    if (MediaQuery.disableAnimationsOf(context)) return;
    final style = _typedStyle(context);
    final scaler = MediaQuery.textScalerOf(context);
    final line = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: Directionality.of(context),
      textScaler: scaler,
    )..layout();
    // The field's own insets and its two buttons.
    final fits = line.width <= from.width - 24 - 96;
    line.dispose();
    if (!fits) return;
    final fill = context.t.surface2;
    _waiting = OverlayEntry(
      builder: (_) => IgnorePointer(
        child: Material(
          type: MaterialType.transparency,
          child: Stack(
            children: [
              _typedText(
                rect: from,
                radius: BorderRadius.circular(WarmPopTokens.radiusXl),
                fill: fill,
                padding: _fieldPadding,
                width: from.width,
                child: Text(text, style: style, textScaler: scaler),
              ),
            ],
          ),
        ),
      ),
    );
    overlay.insert(_waiting!);
  }

  void _takeOff() {
    _waiting?.remove();
    _waiting?.dispose();
    _waiting = null;
  }
}

/// The field puts its text 16 in, centred in 48.
const _fieldPadding = EdgeInsets.fromLTRB(16, 14, 8, 0);

/// The bubble's own text style, in the app font from [context].
TextStyle _typedStyle(BuildContext context) =>
    DefaultTextStyle.of(context).style.merge(
      TextStyle(
        color: context.t.ink,
        fontSize: AppType.body,
        height: 22 / AppType.body,
        decoration: TextDecoration.none,
      ),
    );

/// What was typed on its way from the field's box to the bubble's.
Widget _typedText({
  required Rect rect,
  required BorderRadius radius,
  required Color fill,
  required EdgeInsets padding,
  required double width,
  required Widget child,
}) => Positioned.fromRect(
  rect: rect,
  child: DecoratedBox(
    decoration: BoxDecoration(color: fill, borderRadius: radius),
    child: ClipRRect(
      borderRadius: radius,
      child: Padding(
        padding: padding,
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: 0,
          minHeight: 0,
          maxWidth: width,
          maxHeight: double.infinity,
          child: child,
        ),
      ),
    ),
  ),
);

/// C3: decides, once per message id, whether a row gets an entrance. The
/// first list the screen sees is history (none), and a re-emit of a known
/// id never replays one. Only the newest two rows may move (L5).
class ChatEntrances {
  final Set<String> _known = {};
  bool _primed = false;
  final Map<String, BubbleMotion> _motion = {};
  final Map<String, SendFlight> _flights = {};
  SendFlight? _pendingFlight;
  DateTime? _pendingAt;

  /// L6: a new send snaps every running entrance to its end.
  final ValueNotifier<int> snap = ValueNotifier(0);

  /// What the composer shrinks by on a send, for the new row to take over.
  late final held = HeldSpace(onLimit: () => _pendingFlight?._takeOff());

  /// C1: the next own text row flies from [flight]. Null = the simple rise.
  void sending(SendFlight? flight) {
    _pendingFlight?._takeOff();
    _pendingFlight = flight;
    _pendingAt = DateTime.now();
    snap.value++;
    held.hold();
  }

  /// [newestFirst] is the whole list as the screen will draw it. Returns
  /// how many of their messages arrived while [atBottom] was false (C7).
  int observe(
    List<Message> newestFirst, {
    required String myId,
    required bool atBottom,
  }) {
    if (!_primed) {
      _primed = true;
      _known.addAll(newestFirst.map((m) => m.localId));
      return 0;
    }
    var below = 0;
    for (var i = 0; i < newestFirst.length; i++) {
      final m = newestFirst[i];
      if (!_known.add(m.localId) || i >= 2 || m.type == 'system') continue;
      final mine = m.senderId == myId;
      if (!mine) {
        atBottom ? _motion[m.localId] = BubbleMotion.arrive : below++;
        continue;
      }
      final flight = _pendingFlight;
      final fresh =
          _pendingAt != null &&
          DateTime.now().difference(_pendingAt!) < const Duration(seconds: 2);
      if (flight != null &&
          fresh &&
          atBottom &&
          const {'text', 'voice', 'sticker'}.contains(m.type)) {
        _motion[m.localId] = BubbleMotion.grow;
        _flights[m.localId] = flight;
      } else {
        _motion[m.localId] = BubbleMotion.send;
        flight?._takeOff();
      }
      held.handOver();
      _pendingFlight = null;
    }
    return below;
  }

  /// The row's entrance, handed out once.
  BubbleMotion? take(String localId) => _motion.remove(localId);

  SendFlight? takeFlight(String localId) => _flights.remove(localId);

  void dispose() {
    for (final flight in [?_pendingFlight, ..._flights.values]) {
      flight._takeOff();
    }
    snap.dispose();
    held.dispose();
  }
}

/// A tall composer (several lines, a reply) shrinks on the frame of the tap,
/// a moment before the new bubble is in the list. The chat would drop by that
/// and then rise. So [ComposerSpace] keeps its height until the bubble's row
/// takes the difference over. That happens while laying out: the composer goes
/// first, then the list.
class HeldSpace extends ChangeNotifier {
  HeldSpace({this.onLimit});

  final VoidCallback? onLimit;
  bool _on = false;
  bool _handOver = false;
  double _given = 0;
  Timer? _limit;

  void hold() {
    _on = true;
    _limit?.cancel();
    // No bubble came: the send failed.
    _limit = Timer(WarmPopTokens.motionSlow, () {
      _letGo();
      onLimit?.call();
    });
  }

  /// The bubble's row is in the frame being built.
  void handOver() {
    _given = 0;
    if (!_on) return;
    _handOver = true;
    _letGo();
  }

  void _letGo() {
    _limit?.cancel();
    _on = false;
    notifyListeners();
  }

  double _take() {
    final given = _given;
    _given = 0;
    return given;
  }

  @override
  void dispose() {
    _limit?.cancel();
    super.dispose();
  }
}

/// See [HeldSpace]. The composer stays at the bottom; the space is above it.
class ComposerSpace extends SingleChildRenderObjectWidget {
  const ComposerSpace({super.key, required this.held, required super.child});

  final HeldSpace held;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderComposerSpace(held);
}

class _RenderComposerSpace extends RenderShiftedBox {
  _RenderComposerSpace(this.held) : super(null);

  final HeldSpace held;
  double _height = 0;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    held.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    held.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void performLayout() {
    final composer = child!..layout(constraints, parentUsesSize: true);
    final own = composer.size.height;
    final extra = math.max(0.0, _height - own);
    if (held._handOver) {
      held
        .._handOver = false
        .._given = extra;
    }
    _height = held._on ? own + extra : own;
    size = constraints.constrain(Size(composer.size.width, _height));
    (composer.parentData! as BoxParentData).offset = Offset(0, _height - own);
  }
}

/// Wraps one chat row. [motion] is read once, when the row is first built.
/// [leaving] (C10) fades the row and closes its height, then [onLeft].
class BubbleEntrance extends StatefulWidget {
  const BubbleEntrance({
    super.key,
    required this.motion,
    required this.child,
    this.takenOver = 0,
    this.held,
    this.flight,
    this.snap,
    this.leaving = false,
    this.onLeft,
  });

  final BubbleMotion? motion;

  /// The height the row above loses in the same frame, because the run's time
  /// line moves down to this one. The row starts with that much, so the rows
  /// above only move up; leaving, it gives it back at once.
  final double takenOver;

  /// An own message also takes over what the composer shrank by.
  final HeldSpace? held;
  final SendFlight? flight;
  final Listenable? snap;
  final bool leaving;
  final VoidCallback? onLeft;
  final Widget child;

  @override
  State<BubbleEntrance> createState() => _BubbleEntranceState();
}

class _BubbleEntranceState extends State<BubbleEntrance>
    with SingleTickerProviderStateMixin {
  late final BubbleMotion? _motion = widget.motion;
  late final AnimationController _c = AnimationController(
    vsync: this,
    value: _motion == null ? 1 : 0,
    duration: switch (_motion) {
      BubbleMotion.grow => WarmPopTokens.motionSend,
      BubbleMotion.arrive => WarmPopTokens.motionArrive,
      _ => WarmPopTokens.motionEnter,
    },
    reverseDuration: WarmPopTokens.motionExit,
  );
  late final CurvedAnimation _eased = CurvedAnimation(
    parent: _c,
    curve: _motion == BubbleMotion.grow
        ? WarmPopTokens.curveMove
        : WarmPopTokens.curveEnter,
    // L3: leaving accelerates away in real time.
    reverseCurve: WarmPopTokens.curveExit.flipped,
  );
  // Read when the motion starts: the next build has no entrance to hand out.
  late double _takenOver = widget.takenOver;
  bool _leaving = false;
  final _content = GlobalKey();
  final _boundary = GlobalKey();
  OverlayEntry? _overlay;
  bool _started = false;

  /// Snapshot flight: the row paints at alpha 1/255 for its first frame so
  /// the snapshot has pixels, then hides until the copy lands.
  bool _ghost = false;
  ui.Image? _shot;

  bool get _landed => _motion != BubbleMotion.grow || _c.isCompleted;

  @override
  void initState() {
    super.initState();
    widget.snap?.addListener(_snapToEnd);
    _c.addStatusListener((s) {
      if (!s.isAnimating) _removeOverlay();
      if (s.isDismissed && _leaving) widget.onLeft?.call();
      if (s.isCompleted && _motion == BubbleMotion.grow && mounted) {
        setState(() {});
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started || _motion == null) return;
    _started = true;
    final reduced = MediaQuery.disableAnimationsOf(context);
    if (reduced) {
      _c.value = 1;
      return;
    }
    _c.forward();
    final flight = widget.flight;
    if (_motion == BubbleMotion.grow && flight != null) {
      _ghost = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _fly(flight));
    }
  }

  @override
  void didUpdateWidget(BubbleEntrance old) {
    super.didUpdateWidget(old);
    if (!widget.leaving || _leaving) return;
    _leaving = true;
    _takenOver = widget.takenOver;
    _removeOverlay();
    if (MediaQuery.disableAnimationsOf(context)) {
      _c.value = 0;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => widget.onLeft?.call(),
      );
    } else {
      _c.reverse(from: 1);
    }
  }

  void _snapToEnd() {
    if (_c.isAnimating && !_leaving) _c.value = 1;
  }

  void _fly(SendFlight flight) {
    flight._takeOff();
    if (!mounted) return;
    final ghost = _ghost;
    _ghost = false;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final box = _bubbleBox();
    if (overlay == null || !_c.isAnimating) {
      if (ghost) setState(() {});
      return;
    }
    final text = flight.text;
    if (text != null && box != null) {
      _insert(overlay, _textFlight(flight, text));
    } else {
      final rest = box?.rect ?? _visualRect();
      final shot = rest == null ? null : _snapshot(rest);
      if (shot == null) {
        _c.value = 1; // nothing to fly: show the bubble where it rests
      } else {
        _insert(overlay, _shotFlight(flight.from, rest!, shot));
      }
    }
    setState(() {});
  }

  void _insert(OverlayState overlay, Widget flight) {
    _overlay = OverlayEntry(builder: (_) => IgnorePointer(child: flight));
    overlay.insert(_overlay!);
  }

  /// The field's box turns into the bubble: size, corners, fill, padding.
  Widget _textFlight(SendFlight flight, String text) {
    final t = context.t;
    final style = _typedStyle(context);
    final scaler = MediaQuery.textScalerOf(context);
    return Material(
      type: MaterialType.transparency,
      child: AnimatedBuilder(
        animation: _eased,
        builder: (context, _) {
          final target = _bubbleBox();
          if (target == null) return const SizedBox.shrink();
          final v = _eased.value;
          const pad = EdgeInsets.symmetric(horizontal: 12, vertical: 9);
          final inner = target.rect.width - pad.horizontal;
          return Stack(
            children: [
              _typedText(
                rect: Rect.lerp(flight.from, target.rect, v)!,
                radius: BorderRadius.lerp(
                  BorderRadius.circular(WarmPopTokens.radiusXl),
                  target.radius,
                  v,
                )!,
                fill: Color.lerp(t.surface2, target.fill, v)!,
                padding: EdgeInsets.lerp(_fieldPadding, pad, v)!,
                // Laid out at the bubble's width all the way, so the text
                // wraps once, as it will in the bubble.
                width: inner > 0 ? inner + 1 : 0, // +1: rounding never wraps
                child: Text(text, style: style, textScaler: scaler),
              ),
            ],
          );
        },
      ),
    );
  }

  /// A snapshot of the bubble starts small inside the composer and grows to
  /// where the bubble rests.
  Widget _shotFlight(Rect from, Rect rest, ({ui.Image image, Rect src}) shot) {
    _shot = shot.image;
    final s = (from.height / rest.height).clamp(0.2, 1.0);
    final start = Rect.fromLTWH(
      from.left + 12,
      from.center.dy - rest.height * s / 2,
      rest.width * s,
      rest.height * s,
    );
    return AnimatedBuilder(
      animation: _eased,
      builder: (context, _) => Stack(
        children: [
          Positioned.fromRect(
            rect: Rect.lerp(start, rest, _eased.value)!,
            child: CustomPaint(painter: _ShotPainter(shot.image, shot.src)),
          ),
        ],
      ),
    );
  }

  ({ui.Image image, Rect src})? _snapshot(Rect rest) {
    final rb = _boundary.currentContext?.findRenderObject();
    if (rb is! RenderRepaintBoundary || !rb.hasSize || !rb.attached) {
      return null;
    }
    try {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final local = rest.shift(-rb.localToGlobal(Offset.zero));
      return (
        image: rb.toImageSync(pixelRatio: dpr),
        src: Rect.fromLTRB(
          local.left * dpr,
          local.top * dpr,
          local.right * dpr,
          local.bottom * dpr,
        ),
      );
    } catch (_) {
      return null; // a missed snapshot only skips the flight
    }
  }

  /// No fill box (emoji, sticker): the box [ChatBubbleFrame] marks.
  Rect? _visualRect() {
    final root = _content.currentContext?.findRenderObject();
    if (root == null) return null;
    final queue = <RenderObject>[root];
    while (queue.isNotEmpty) {
      final r = queue.removeAt(0);
      if (r is RenderMetaData &&
          r.metaData == ChatBubbleFrame.box &&
          r.hasSize &&
          r.size.height > 0) {
        return r.localToGlobal(Offset.zero) & r.size;
      }
      r.visitChildren(queue.add);
    }
    return null;
  }

  /// The bubble's own fill box inside this row: rect, radius and colour.
  ({Rect rect, BorderRadius radius, Color fill})? _bubbleBox() {
    final root = _content.currentContext;
    if (root == null || !root.mounted) return null;
    ({Rect rect, BorderRadius radius, Color fill})? found;
    void visit(Element e) {
      if (found != null) return;
      final w = e.widget;
      if (w is DecoratedBox &&
          w.position == DecorationPosition.background &&
          w.decoration is BoxDecoration) {
        final d = w.decoration as BoxDecoration;
        final box = e.renderObject;
        if (d.color != null &&
            d.borderRadius != null &&
            box is RenderBox &&
            box.hasSize &&
            box.attached) {
          found = (
            rect: box.localToGlobal(Offset.zero) & box.size,
            radius: d.borderRadius!.resolve(TextDirection.ltr),
            fill: d.color!,
          );
          return;
        }
      }
      e.visitChildren(visit);
    }

    (root as Element).visitChildren(visit);
    return found;
  }

  void _removeOverlay() {
    _overlay?.remove();
    _overlay?.dispose();
    _overlay = null;
    _shot?.dispose();
    _shot = null;
  }

  @override
  void dispose() {
    widget.snap?.removeListener(_snapToEnd);
    _removeOverlay();
    _eased.dispose();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keyed, so the row keeps its state when it starts leaving.
    final child = KeyedSubtree(
      key: _content,
      child: _motion == BubbleMotion.grow
          ? RepaintBoundary(key: _boundary, child: widget.child)
          : widget.child,
    );
    if (_leaving) {
      return ClipRect(
        child: _RowHeight(
          progress: _eased,
          takenOver: _takenOver,
          leaving: true,
          child: FadeTransition(opacity: _eased, child: child),
        ),
      );
    }
    if (_motion == null) return child;
    final mine = _motion != BubbleMotion.arrive;
    final rise = _motion == BubbleMotion.arrive ? 8.0 : 12.0;
    return ClipRect(
      child: _RowHeight(
        progress: _eased,
        takenOver: _takenOver,
        held: widget.held,
        leaving: false,
        child: switch (_motion) {
          BubbleMotion.grow => FadeTransition(
            opacity: _landed
                ? kAlwaysCompleteAnimation
                : AlwaysStoppedAnimation(_ghost ? 1 / 255 : 0),
            child: child,
          ),
          _ => AnimatedBuilder(
            animation: _eased,
            child: child,
            builder: (context, child) => Opacity(
              opacity: _eased.value.clamp(0.0, 1.0),
              child: Transform.translate(
                offset: Offset(0, rise * (1 - _eased.value)),
                child: Transform.scale(
                  scale: 0.96 + 0.04 * _eased.value,
                  alignment: mine
                      ? Alignment.bottomRight
                      : Alignment.bottomLeft,
                  child: child,
                ),
              ),
            ),
          ),
        },
      ),
    );
  }
}

/// The row's height while it comes or goes; its bottom edge stays put, and the
/// [ClipRect] around it cuts the top. `SizeTransition` starts from nothing.
class _RowHeight extends SingleChildRenderObjectWidget {
  const _RowHeight({
    required this.progress,
    required this.takenOver,
    required this.leaving,
    this.held,
    required super.child,
  });

  final Animation<double> progress;
  final double takenOver;
  final HeldSpace? held;
  final bool leaving;

  @override
  _RenderRowHeight createRenderObject(BuildContext context) =>
      _RenderRowHeight(progress, takenOver, leaving, held);

  @override
  void updateRenderObject(BuildContext context, _RenderRowHeight box) => box
    ..takenOver = takenOver
    ..leaving = leaving
    ..markNeedsLayout();
}

class _RenderRowHeight extends RenderShiftedBox {
  _RenderRowHeight(this.progress, this.takenOver, this.leaving, this._held)
    : super(null);

  final Animation<double> progress;
  double takenOver;
  bool leaving;
  final HeldSpace? _held;

  /// Known at the first layout, right after the composer's.
  late final double _fromComposer = _held?._take() ?? 0;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    progress.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    progress.removeListener(markNeedsLayout);
    super.detach();
  }

  @override
  void performLayout() {
    final row = child!..layout(constraints, parentUsesSize: true);
    final full = row.size.height;
    // Coming: at least 1 dp, or the list skips painting the row and a flight
    // finds nothing to copy.
    final (from, to) = leaving
        ? (0.0, math.max(0.0, full - takenOver))
        : (math.max(1.0, takenOver + _fromComposer), full);
    size = Size(row.size.width, ui.lerpDouble(from, to, progress.value)!);
    (row.parentData! as BoxParentData).offset = Offset(0, size.height - full);
  }
}

class _ShotPainter extends CustomPainter {
  _ShotPainter(this.image, this.src);
  final ui.Image image;
  final Rect src;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawImageRect(
    image,
    src,
    Offset.zero & size,
    Paint()..filterQuality = FilterQuality.medium,
  );

  @override
  bool shouldRepaint(_ShotPainter old) => old.image != image;
}
