import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';

import '../theme/page_motion.dart';
import '../theme/tokens.dart';

/// Runs a menu in on `springPop` and out on `springPopOut` (wave 6). It goes a
/// little past 1 on the way in, and can be turned round halfway with its speed
/// kept. [still]: a plain 150 ms fade (L7).
class PopSprings extends AnimationController {
  PopSprings({required super.vsync, this.still = false})
    : super(upperBound: 2); // room past 1

  bool still;

  SpringSimulation _to(SpringDescription spring, double end) =>
      SpringSimulation(
        spring,
        value,
        end,
        velocity,
        tolerance: const Tolerance(distance: .002, velocity: .05),
        snapToEnd: true,
      );

  @override
  TickerFuture forward({double? from}) => still
      ? animateTo(1, duration: WarmPopTokens.motionFast)
      : animateWith(_to(WarmPopTokens.springPop, 1));

  @override
  TickerFuture reverse({double? from}) => still
      ? animateBack(0, duration: WarmPopTokens.motionFast)
      : animateBackWith(_to(WarmPopTokens.springPopOut, 0));
}

/// For the barrier of a route on [PopSprings]: the spring is the curve, and
/// Flutter's own curves refuse a value past 1.
class PopBarrierCurve extends Curve {
  const PopBarrierCurve();

  @override
  double transform(double t) => t.clamp(0.0, 1.0);
}

/// The way a card grows out of the thing that opened it: from under half its
/// size at [origin], solid well before it is full size. [animation] is a
/// [PopSprings].
///
/// While it moves, it is a picture of itself ([PictureWhile]).
class PopIn extends StatelessWidget {
  const PopIn({
    super.key,
    required this.animation,
    required this.origin,
    required this.child,
  });

  final Animation<double> animation;
  final Alignment origin;
  final Widget child;

  /// Room for the shadow around the card.
  static const _bleed = 24.0;

  static final _solid = Animatable.fromCallback(
    (v) => WarmPopTokens.curveEnter.transform((v * 1.6).clamp(0.0, 1.0)),
  );

  @override
  Widget build(BuildContext context) {
    // A transition, not Opacity: a dimmed offline row must not sit under a
    // second opacity layer (tests check that).
    Widget fading(Widget child) =>
        FadeTransition(opacity: animation.drive(_solid), child: child);
    if (MediaQuery.disableAnimationsOf(context)) return fading(child);
    return AnimatedBuilder(
      animation: animation,
      child: fading(
        _Bleed(
          by: _bleed,
          child: PictureWhile(
            animation: animation,
            child: Padding(
              padding: const EdgeInsets.all(_bleed),
              child: child,
            ),
          ),
        ),
      ),
      builder: (context, child) => Transform.scale(
        scale: .45 + .55 * animation.value,
        alignment: origin,
        child: child,
      ),
    );
  }
}

/// Its child is [by] larger on every side than the place it takes, so what is
/// drawn around a card is in the card's picture.
class _Bleed extends SingleChildRenderObjectWidget {
  const _Bleed({required this.by, required super.child});

  final double by;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderBleed(by);
}

class _RenderBleed extends RenderShiftedBox {
  _RenderBleed(this.by) : super(null);

  final double by;

  @override
  void performLayout() {
    final box = child!
      ..layout(
        BoxConstraints(
          minWidth: constraints.minWidth + 2 * by,
          maxWidth: constraints.maxWidth + 2 * by,
          minHeight: constraints.minHeight + 2 * by,
          maxHeight: constraints.maxHeight + 2 * by,
        ),
        parentUsesSize: true,
      );
    size = Size(box.size.width - 2 * by, box.size.height - 2 * by);
    (box.parentData! as BoxParentData).offset = Offset(-by, -by);
  }
}

/// A small action card that grows from the button that opened it (Home's
/// "+" menu, H-3; the chat's attach menu, W4; the long-press menu, C6), with
/// all its rows together.
class MenuCard extends StatelessWidget {
  const MenuCard({
    super.key,
    required this.animation,
    required this.origin,
    required this.children,
    this.cardKey,
    this.padding = const EdgeInsets.fromLTRB(16, 8, 16, 8),
    this.radius = WarmPopTokens.radiusLg,
  });

  /// On the card inside the scale, so a test reads the drawn size.
  final Key? cardKey;

  final Animation<double> animation;

  /// The corner nearest the button, e.g. [Alignment.bottomRight].
  final Alignment origin;
  final List<Widget> children;
  final EdgeInsets padding;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final radius = BorderRadius.circular(this.radius);
    return PopIn(
      animation: animation,
      origin: origin,
      child: ConstrainedBox(
        key: cardKey,
        constraints: BoxConstraints(
          minWidth: 200,
          maxWidth: math.max(200, MediaQuery.sizeOf(context).width - 24),
        ),
        child: IntrinsicWidth(
          // Colour on a Material so the rows' ink splash shows; shadow on
          // the box.
          child: DecoratedBox(
            decoration: BoxDecoration(
              borderRadius: radius,
              boxShadow: WarmPopTokens.cardShadow(t.shadow),
            ),
            child: Material(
              color: t.surface,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: radius,
                side: BorderSide(color: t.line),
              ),
              // Scrolls only when the parent caps its height (W8 at 200 %
              // text).
              child: SingleChildScrollView(
                padding: padding,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: children,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
