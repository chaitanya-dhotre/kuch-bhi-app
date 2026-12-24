import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'expiry_badge.dart' show ChatBubbleGeometry;

/// How wide a photo of [aspect] is drawn when it covers [box]; at most twice
/// the box, for panoramas.
double coverWidth(Size box, double aspect) => math.min(
  math.max(box.width, box.height * aspect),
  box.width * 2,
);

/// The same for a photo's own bubble. The bubble and the viewer ask for this
/// size, so the viewer finds the photo ready.
double bubblePhotoWidth(BuildContext context, double aspect) {
  final width = ChatBubbleGeometry.attachmentWidthOf(context);
  return coverWidth(
    Size(width, ChatBubbleGeometry.mediaHeight(width, aspect)),
    aspect,
  );
}

/// The full photo decoded for a box [width] dp wide.
ImageProvider photoAt(BuildContext context, File full, double width) =>
    ResizeImage.resizeIfNeeded(
      (width * MediaQuery.devicePixelRatioOf(context)).round(),
      null,
      FileImage(full),
    );

/// A photo, or a video's picture, that flies between its tile and the viewer
/// (wave 6). Both ends must be exactly the picture's box: the viewer's has the
/// picture's own shape, the tile's shows the part that fits, and on the way it
/// is cropped from one into the other. A tile's corners come along, and one
/// that is half under a bar goes under it again.
class MediaHero extends StatelessWidget {
  const MediaHero({
    super.key,
    required this.tag,
    required this.child,
    this.over,
  });

  final Object tag;
  final Widget child;

  /// In the viewer: the playing video, which fades into its picture on the way
  /// home.
  final Widget? over;

  @override
  Widget build(BuildContext context) => Hero(
    tag: tag,
    curve: Curves.linear, // motion-allow: the route's spring is the curve
    createRectTween: (begin, end) => RectTween(begin: begin, end: end),
    flightShuttleBuilder: _fly,
    child: child,
  );

  static Widget _fly(
    BuildContext context,
    Animation<double> _,
    HeroFlightDirection direction,
    BuildContext from,
    BuildContext to,
  ) {
    final opening = direction == HeroFlightDirection.push;
    final tile = opening ? from : to, viewer = opening ? to : from;
    // The route's own: a flight that turns round halfway keeps this widget.
    final page = ModalRoute.of(viewer)!.animation!;
    final screen = Offset.zero & MediaQuery.sizeOf(context);
    final window = _windowOf(tile) ?? screen;
    final corners =
        tile
            .findAncestorWidgetOfExactType<ClipRRect>()
            ?.borderRadius
            .resolve(Directionality.of(context)) ??
        BorderRadius.zero;
    final over = viewer.findAncestorWidgetOfExactType<MediaHero>()?.over;
    return AnimatedBuilder(
      animation: page,
      child: (tile.widget as Hero).child,
      builder: (context, picture) {
        final v = page.value;
        return _Window(
          rect: Rect.lerp(window, screen, v)!,
          child: ClipRRect(
            borderRadius: BorderRadius.lerp(corners, BorderRadius.zero, v)!,
            child: Stack(
              fit: StackFit.expand,
              children: [
                picture!,
                if (over != null)
                  Opacity(opacity: ((v - .3) / .7).clamp(0, 1), child: over),
              ],
            ),
          ),
        );
      },
    );
  }

  /// The part of the screen [tile] can be seen in: inside every list around
  /// it, and below what floats over the top of the page.
  static Rect? _windowOf(BuildContext tile) {
    final top = tile
        .getInheritedWidgetOfExactType<MediaQuery>()!
        .data
        .padding
        .top;
    Rect? seen;
    for (
      RenderObject? r = tile.findRenderObject()?.parent;
      r != null;
      r = r.parent
    ) {
      if (r is! RenderAbstractViewport || r is! RenderBox) continue;
      final RenderBox box = r as RenderBox;
      if (!box.hasSize) continue;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      seen = seen?.intersect(rect) ?? rect;
    }
    if (seen == null || seen.top >= top) return seen;
    return Rect.fromLTRB(seen.left, top, seen.right, seen.bottom);
  }
}

/// Shows its child only inside [rect] of the screen.
class _Window extends SingleChildRenderObjectWidget {
  const _Window({required this.rect, required super.child});

  final Rect rect;

  @override
  _RenderWindow createRenderObject(BuildContext context) => _RenderWindow(rect);

  @override
  void updateRenderObject(BuildContext context, _RenderWindow box) =>
      box.rect = rect;
}

class _RenderWindow extends RenderProxyBox {
  _RenderWindow(this._rect);

  Rect _rect;
  set rect(Rect value) {
    if (value == _rect) return;
    _rect = value;
    markNeedsPaint();
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void paint(PaintingContext context, Offset offset) {
    final seen = _rect.shift(-localToGlobal(Offset.zero));
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      seen,
      super.paint,
      oldLayer: _clip.layer,
    );
  }

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}
