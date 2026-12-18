import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Grows a widget's touch area without changing its layout or drawing
/// (widget sweep A2/A4: 48 dp targets on small drawn shapes).
///
/// A touch up to [vertical] dp above or below the child is clamped onto the
/// child's nearest edge and hit-tested there. The extra area only works
/// where the ancestors' own bounds reach it (a `Transform` or a parent with
/// room around it); it never takes touches outside them.
class HitPad extends SingleChildRenderObjectWidget {
  const HitPad({super.key, required this.vertical, super.child});

  final double vertical;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderHitPad(vertical);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderHitPad).vertical = vertical;
  }
}

class _RenderHitPad extends RenderProxyBox {
  _RenderHitPad(this.vertical);

  double vertical;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final c = child;
    if (c == null) return false;
    final h = size.height;
    if (position.dx < 0 || position.dx >= size.width) return false;
    if (position.dy < -vertical || position.dy >= h + vertical) return false;
    // Keep the point just inside the child (contains() is exclusive at h).
    final y = position.dy.clamp(0.0, h > 0.5 ? h - 0.5 : 0.0);
    return c.hitTest(result, position: Offset(position.dx, y));
  }
}
