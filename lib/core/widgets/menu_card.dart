import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/tokens.dart';

/// A small action card that grows from the button that opened it (Home's
/// "+" menu, H-3; the chat's attach menu, W4). Opens like the long-press
/// menu (C6): scale 0.95 → 1 from [origin] with a fade, rows 30 ms apart;
/// closes with no stagger. Under reduced motion it only fades.
class MenuCard extends StatelessWidget {
  const MenuCard({
    super.key,
    required this.animation,
    required this.origin,
    required this.children,
    this.cardKey,
  });

  /// On the card inside the scale, so a test reads the drawn size.
  final Key? cardKey;

  final Animation<double> animation;

  /// The corner nearest the button, e.g. [Alignment.bottomRight].
  final Alignment origin;
  final List<Widget> children;

  static const _stepMs = 30;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final reduce = MediaQuery.disableAnimationsOf(context);
    final openMs = WarmPopTokens.motionBase.inMilliseconds;
    final rowMs = WarmPopTokens.motionFast.inMilliseconds;

    Widget row(int i, Widget child) => AnimatedBuilder(
      animation: animation,
      builder: (context, child) {
        final v = animation.value;
        final stagger = !reduce && animation.status != AnimationStatus.reverse;
        final start = i * _stepMs / openMs;
        // A transition, not Opacity: a dimmed offline row must not sit
        // under a second opacity layer (tests check that).
        return FadeTransition(
          opacity: AlwaysStoppedAnimation(
            stagger
                ? Interval(
                    start.clamp(0.0, 1.0),
                    (start + rowMs / openMs).clamp(0.0, 1.0),
                  ).transform(v)
                : 1,
          ),
          child: child,
        );
      },
      child: child,
    );

    final radius = BorderRadius.circular(WarmPopTokens.radiusLg);
    // Colour on a Material so the rows' ink splash shows; shadow on the box.
    final card = DecoratedBox(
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
        // Scrolls only when the parent caps its height (W8 at 200 % text).
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < children.length; i++) row(i, children[i]),
            ],
          ),
        ),
      ),
    );

    final sized = ConstrainedBox(
      key: cardKey,
      constraints: BoxConstraints(
        minWidth: 200,
        maxWidth: math.max(200, MediaQuery.sizeOf(context).width - 24),
      ),
      child: IntrinsicWidth(child: card),
    );

    return FadeTransition(
      opacity: animation,
      child: reduce
          ? sized
          : AnimatedBuilder(
              animation: animation,
              builder: (context, child) => Transform.scale(
                scale:
                    0.95 +
                    0.05 * WarmPopTokens.curveEnter.transform(animation.value),
                alignment: origin,
                child: child,
              ),
              child: sized,
            ),
    );
  }
}
