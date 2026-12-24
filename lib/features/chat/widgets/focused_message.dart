import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../core/theme/tokens.dart';
import '../../../core/widgets/menu_card.dart';
import 'message_body_text.dart' show SelectableMessage;

/// W8 / D-5: a long-pressed message over a blurred chat. The copy of the
/// bubble lifts in place (1.0 → 1.03), the emoji bar sits above it and the
/// action list below, both growing out of the corner nearest the bubble. Not
/// enough room: the bubble slides to fit. Every part runs on one spring
/// ([PopSprings]): one gesture, no stagger, this opens many times a day.
///
/// Behind it is a picture of the chat, blurred once (wave 6): blurring the
/// live chat on every frame missed up to 33 frames on the M52.
///
/// Completes once the overlay is fully gone, so the caller can show the
/// real bubble again without a frame where both are drawn.
Future<void> showFocusedMessage({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  final route = _FocusedRoute(
    builder: builder,
    below: ModalRoute.of(context),
    still: MediaQuery.disableAnimationsOf(context),
  );
  Navigator.of(context, rootNavigator: true).push(route);
  return route.completed;
}

class _FocusedRoute extends PopupRoute<void> {
  _FocusedRoute({
    required this.builder,
    required this.below,
    required this.still,
  });

  final WidgetBuilder builder;

  /// The page the message is on.
  final ModalRoute<dynamic>? below;
  final bool still;

  @override
  AnimationController createAnimationController() =>
      PopSprings(vsync: navigator!, still: still);

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => false; // the backdrop handles taps

  @override
  String? get barrierLabel => null;

  /// The spring sets its own time.
  @override
  Duration get transitionDuration => WarmPopTokens.motionFast;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) =>
      // The route has no Material above it: text needs one for its style.
      Material(type: MaterialType.transparency, child: builder(context));
}

/// [page] as it is on the screen, blurred, from a picture at half a pixel per
/// dp. All of it runs on the graphics chip.
ui.Image? _blurredPicture(RenderObject? page) {
  if (page is! RenderRepaintBoundary || !page.attached || !page.hasSize) {
    return null;
  }
  try {
    final small = page.toImageSync(pixelRatio: .5);
    final size = Size(small.width.toDouble(), small.height.toDouble());
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..saveLayer(
        Offset.zero & size,
        Paint()
          ..imageFilter = ui.ImageFilter.blur(
            sigmaX: 6,
            sigmaY: 6,
            tileMode: TileMode.clamp,
          ),
      )
      ..drawImage(small, Offset.zero, Paint())
      ..restore();
    final picture = recorder.endRecording();
    final blurred = picture.toImageSync(small.width, small.height);
    picture.dispose();
    small.dispose();
    return blurred;
  } catch (_) {
    return null; // only darker, then
  }
}

/// The overlay's content. [anchor] is the bubble's rect on screen and
/// [bubble] its copy; without them (tests, no bubble on screen) the bar and
/// list sit centred. [rows] gets a function that turns the copy into text
/// that can be selected.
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
  final List<Widget> Function(VoidCallback? selectText) rows;
  final Key? menuKey;

  @override
  State<FocusedMessageLayout> createState() => _FocusedMessageLayoutState();
}

class _FocusedMessageLayoutState extends State<FocusedMessageLayout>
    with SingleTickerProviderStateMixin {
  ui.Image? _behind;
  bool _asked = false;

  /// "Select text": the bar and the list go, the message stays.
  bool _selecting = false;
  final _text = GlobalKey<SelectionAreaState>();

  /// Out of the way (past any overshoot) until the bar and the list leave.
  late final _tools = PopSprings(vsync: this)..value = 2;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tools.still = MediaQuery.disableAnimationsOf(context);
    if (_asked) return;
    _asked = true;
    final route = ModalRoute.of(context);
    if (route is! _FocusedRoute) return;
    // After the frame that hides the real bubble, or it would be in the
    // picture as well.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final page = route.below?.subtreeContext?.findRenderObject();
      final picture = _blurredPicture(page);
      if (picture != null) setState(() => _behind = picture);
    });
  }

  @override
  void dispose() {
    _behind?.dispose();
    _tools.dispose();
    super.dispose();
  }

  Future<void> _selectText() async {
    setState(() => _selecting = true);
    _tools
      ..value = 1
      ..reverse();
    // The text reports itself to the area after the frame it is first in.
    for (var i = 0; i < 2; i++) {
      await WidgetsBinding.instance.endOfFrame;
    }
    if (!mounted) return;
    _text.currentState?.selectableRegion.selectAll(
      SelectionChangedCause.toolbar, // with handles and Copy
    );
  }

  @override
  Widget build(BuildContext context) {
    final animation = ModalRoute.of(context)!.animation!;
    final reduce = MediaQuery.disableAnimationsOf(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final screen = MediaQuery.sizeOf(context);
    final anchor = widget.bubble == null ? null : widget.anchor;
    final mine = widget.isMine;
    // The bar and the list: with the whole menu, and away on their own.
    final tools = AnimationMin<double>(animation, _tools);
    final seen = animation.drive(
      Animatable.fromCallback((v) => v.clamp(0.0, 1.0)),
    );

    void close() => Navigator.of(context).maybePop();

    final behind = _behind;
    final backdrop = GestureDetector(
      key: const Key('focused-message-backdrop'),
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true, // TalkBack gets the list's Close row
      onTap: close,
      onVerticalDragEnd: (d) {
        if ((d.primaryVelocity ?? 0) > 200) close();
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (behind != null)
            RawImage(
              image: behind,
              fit: BoxFit.fill,
              opacity: seen,
              filterQuality: FilterQuality.low,
            ),
          // Without the picture, darker, so the bubble still stands out.
          AnimatedBuilder(
            animation: seen,
            builder: (_, _) => ColoredBox(
              color: Colors.black.withValues(
                alpha:
                    seen.value *
                    (behind != null
                        ? (dark ? 0.4 : 0.22)
                        : (dark ? 0.6 : 0.45)),
              ),
            ),
          ),
        ],
      ),
    );

    Widget? bubble;
    if (anchor != null) {
      final room = screen.height - MediaQuery.paddingOf(context).vertical - 24;
      final h = math.min(
        anchor.height,
        _selecting ? room : screen.height * 0.4,
      );
      Widget copy = widget.bubble!;
      if (_selecting) {
        copy = SelectableMessage(
          area: _text,
          child: SingleChildScrollView(child: copy),
        );
      } else {
        copy = ClipRect(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minHeight: 0,
            maxHeight: double.infinity,
            child: copy,
          ),
        );
      }
      copy = SizedBox(width: anchor.width, height: h, child: copy);
      // Taller than 40 % of the screen: cut there with a fade.
      if (anchor.height > h && !_selecting) {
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
        ignoring: !_selecting,
        child: ExcludeSemantics(
          excluding: !_selecting,
          child: reduce
              ? copy
              : AnimatedBuilder(
                  animation: animation,
                  builder: (context, child) => Transform.scale(
                    scale: 1 + 0.03 * animation.value,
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
              slide: reduce ? const AlwaysStoppedAnimation(1.0) : animation,
            ),
            children: [
              if (bubble != null) LayoutId(id: _Part.bubble, child: bubble),
              LayoutId(
                id: _Part.bar,
                child: IgnorePointer(
                  ignoring: _selecting,
                  child: ExcludeSemantics(
                    excluding: _selecting,
                    child: PopIn(
                      animation: tools,
                      // Grows out of the bubble below it.
                      origin: mine
                          ? Alignment.bottomRight
                          : Alignment.bottomLeft,
                      child: widget.bar,
                    ),
                  ),
                ),
              ),
              LayoutId(
                id: _Part.menu,
                child: IgnorePointer(
                  ignoring: _selecting,
                  child: ExcludeSemantics(
                    excluding: _selecting,
                    child: MenuCard(
                      cardKey: widget.menuKey,
                      animation: tools,
                      origin: mine ? Alignment.topRight : Alignment.topLeft,
                      children: widget.rows(
                        anchor == null ? null : _selectText,
                      ),
                    ),
                  ),
                ),
              ),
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
    // Text being selected may take the bar's room too, but never leaves the
    // screen.
    final to = math.min(
      hi < lo ? lo : from.clamp(lo, hi),
      math.max(top, bottom - bubbleH),
    );
    final bubbleTop = ui.lerpDouble(from, to, slide.value)!;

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
