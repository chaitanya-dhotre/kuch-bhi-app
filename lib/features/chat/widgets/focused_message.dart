import 'dart:math' as math;
import 'dart:ui' show FrameTiming, ImageFilter, lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../core/theme/tokens.dart';
import '../../../core/widgets/menu_card.dart';

/// W8 / D-5: a long-pressed message over a blurred chat. The copy of the
/// bubble lifts in place (1.0 → 1.03), the emoji bar sits above it and the
/// action list below, both on the bubble's side. Not enough room: the
/// bubble slides to fit. Opens in [WarmPopTokens.motionEnter], every part
/// together (one gesture, no stagger: this opens many times a day); closes
/// together in [WarmPopTokens.motionFast] and the copy settles back.
///
/// Completes once the overlay is fully gone, so the caller can show the
/// real bubble again without a frame where both are drawn.
Future<void> showFocusedMessage({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final route = _FocusedRoute(builder: builder);
  Navigator.of(context, rootNavigator: true).push(route);
  return route.completed;
}

/// Null until the first open of this launch is measured (W8 §5).
bool? _blurOk;

/// Tests reset the per-launch blur measure.
@visibleForTesting
void debugResetFocusBlur([bool? ok]) => _blurOk = ok;

class _FocusedRoute extends PopupRoute<void> {
  _FocusedRoute({required this.builder});

  final WidgetBuilder builder;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => false; // the backdrop handles taps

  @override
  String? get barrierLabel => null;

  @override
  Duration get transitionDuration => WarmPopTokens.motionEnter;

  @override
  Duration get reverseTransitionDuration => WarmPopTokens.motionFast;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) =>
      // The route has no Material above it: text needs one for its style.
      Material(type: MaterialType.transparency, child: builder(context));
}

/// The overlay's content. [anchor] is the bubble's rect on screen and
/// [bubble] its copy; without them (tests, no bubble on screen) the bar and
/// list sit centred.
class FocusedMessageLayout extends StatefulWidget {
  const FocusedMessageLayout({
    super.key,
    required this.isMine,
    required this.bar,
    required this.rows,
    this.anchor,
    this.bubble,
    this.menuKey,
  });

  final bool isMine;
  final Rect? anchor;
  final Widget? bubble;
  final Widget bar;
  final List<Widget> rows;
  final Key? menuKey;

  @override
  State<FocusedMessageLayout> createState() => _FocusedMessageLayoutState();
}

class _FocusedMessageLayoutState extends State<FocusedMessageLayout> {
  late final bool _blur = _blurOk ?? true;
  int _slowFrames = 0;
  int _frames = 0;
  bool _measuring = false;

  @override
  void initState() {
    super.initState();
    // W8 §5: measure the blur once per launch, on the first open.
    if (_blurOk == null) {
      _measuring = true;
      SchedulerBinding.instance.addTimingsCallback(_onTimings);
    }
  }

  void _onTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      // The first frame builds the route (no blur cost yet); skip it.
      if (_frames++ == 0) continue;
      if (t.rasterDuration.inMicroseconds > 16000) _slowFrames++;
    }
  }

  @override
  void dispose() {
    if (_measuring) {
      SchedulerBinding.instance.removeTimingsCallback(_onTimings);
      // shortcut: two slow raster frames = dim only for the rest of the
      // launch; a per-device setting if the Redmi check needs one.
      _blurOk = _slowFrames < 2;
      debugPrint(
        '[FocusBlur] frames=$_frames slow=$_slowFrames blur=$_blurOk',
      );
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context)!;
    final animation = route.animation!;
    final reduce = MediaQuery.disableAnimationsOf(context);
    final enter = CurvedAnimation(
      parent: animation,
      curve: WarmPopTokens.curveEnter,
      // Flipped: the exit accelerates away in real time (L3).
      reverseCurve: WarmPopTokens.curveExit.flipped,
    );
    final dark = Theme.of(context).brightness == Brightness.dark;
    final screen = MediaQuery.sizeOf(context);
    final anchor = widget.bubble == null ? null : widget.anchor;
    final mine = widget.isMine;

    void close() => Navigator.of(context).maybePop();

    final backdrop = GestureDetector(
      key: const Key('focused-message-backdrop'),
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true, // TalkBack gets the list's Close row
      onTap: close,
      onVerticalDragEnd: (d) {
        if ((d.primaryVelocity ?? 0) > 200) close();
      },
      child: AnimatedBuilder(
        animation: enter,
        builder: (context, _) {
          final v = enter.value;
          // Dim only (the fallback) is darker so the bubble still stands out.
          final dimAlpha = _blur ? (dark ? 0.4 : 0.2) : (dark ? 0.6 : 0.45);
          final dim = ColoredBox(
            color: Colors.black.withValues(alpha: dimAlpha * v),
            child: const SizedBox.expand(),
          );
          if (!_blur || v == 0) return dim;
          return BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 12 * v, sigmaY: 12 * v),
            child: dim,
          );
        },
      ),
    );

    Widget? bubble;
    if (anchor != null) {
      final h = math.min(anchor.height, screen.height * 0.4);
      Widget copy = SizedBox(
        width: anchor.width,
        height: h,
        child: ClipRect(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minHeight: 0,
            maxHeight: double.infinity,
            child: widget.bubble,
          ),
        ),
      );
      // Taller than 40 % of the screen: cut there with a fade.
      if (anchor.height > h) {
        copy = ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (r) => LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: const [Colors.black, Colors.black, Colors.transparent],
            stops: [0, 1 - 40 / r.height, 1],
          ).createShader(r),
          child: copy,
        );
      }
      bubble = IgnorePointer(
        child: ExcludeSemantics(
          child: reduce
              ? copy
              : AnimatedBuilder(
                  animation: enter,
                  builder: (context, child) => Transform.scale(
                    scale: 1 + 0.03 * enter.value,
                    alignment: mine
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: child,
                  ),
                  child: copy,
                ),
        ),
      );
    }

    final bar = FadeTransition(
      opacity: enter,
      child: reduce
          ? widget.bar
          : ScaleTransition(
              scale: enter.drive(Tween(begin: 0.9, end: 1.0)),
              // Grows out of the bubble below it.
              alignment: mine ? Alignment.bottomRight : Alignment.bottomLeft,
              child: widget.bar,
            ),
    );

    final menu = MenuCard(
      cardKey: widget.menuKey,
      animation: animation,
      origin: mine ? Alignment.topRight : Alignment.topLeft,
      children: widget.rows,
    );

    return Stack(
      children: [
        Positioned.fill(child: backdrop),
        Positioned.fill(
          child: CustomMultiChildLayout(
            delegate: _FocusDelegate(
              anchor: anchor,
              isMine: mine,
              padding: MediaQuery.paddingOf(context),
              // Reduced motion: no slide, the bubble is already in place.
              slide: reduce ? const AlwaysStoppedAnimation(1.0) : enter,
            ),
            children: [
              if (bubble != null) LayoutId(id: _Part.bubble, child: bubble),
              LayoutId(id: _Part.bar, child: bar),
              LayoutId(id: _Part.menu, child: menu),
            ],
          ),
        ),
      ],
    );
  }
}

enum _Part { bubble, bar, menu }

/// Bar above, bubble, list below, as one column that keeps the bubble where
/// it was unless the column would leave the screen; then it slides to fit.
class _FocusDelegate extends MultiChildLayoutDelegate {
  _FocusDelegate({
    required this.anchor,
    required this.isMine,
    required this.padding,
    required this.slide,
  }) : super(relayout: slide);

  final Rect? anchor;
  final bool isMine;
  final EdgeInsets padding;
  final Animation<double> slide;

  static const _gap = 8.0;
  static const _edge = 12.0;

  @override
  void performLayout(Size size) {
    final top = padding.top + _edge;
    final bottom = size.height - padding.bottom - _edge;
    final maxW = size.width - 2 * _edge;

    final bar = layoutChild(_Part.bar, BoxConstraints(maxWidth: maxW));
    var bubbleH = 0.0;
    if (hasChild(_Part.bubble)) {
      bubbleH = layoutChild(_Part.bubble, BoxConstraints.loose(size)).height;
    }
    // The list scrolls when the screen is short (200 % text).
    final menuMax = math.max(
      160.0,
      bottom - top - bar.height - bubbleH - 2 * _gap,
    );
    final menu = layoutChild(
      _Part.menu,
      // The card takes its rows' width; 200 % text may need the full width.
      BoxConstraints(maxWidth: maxW, maxHeight: menuMax),
    );

    final stack = bar.height + _gap + bubbleH + _gap + menu.height;
    final from = anchor?.top ?? (size.height - stack) / 2 + bar.height + _gap;
    final lo = top + bar.height + _gap;
    final hi = bottom - menu.height - _gap - bubbleH;
    final to = hi < lo ? lo : from.clamp(lo, hi);
    final bubbleTop = lerpDouble(from, to, slide.value)!;

    double side(double w) {
      final x = isMine
          ? (anchor?.right ?? size.width - _edge) - _edge - w
          : (anchor?.left ?? _edge) + _edge;
      return x.clamp(_edge, math.max(_edge, size.width - _edge - w));
    }

    if (hasChild(_Part.bubble)) {
      positionChild(_Part.bubble, Offset(anchor!.left, bubbleTop));
    }
    positionChild(
      _Part.bar,
      Offset(side(bar.width), bubbleTop - _gap - bar.height),
    );
    positionChild(
      _Part.menu,
      Offset(side(menu.width), bubbleTop + bubbleH + _gap),
    );
  }

  @override
  bool shouldRelayout(_FocusDelegate old) =>
      old.anchor != anchor ||
      old.isMine != isMine ||
      old.padding != padding ||
      old.slide != slide;
}
