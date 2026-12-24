// Round 2 D6: the crop's geometry, apart from the editor. A crop lives in the photo's
// own pixels, and so do drawings, so nothing slips when the photo is turned.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// The most a photo can be straightened, each way.
const kMaxStraighten = 45.0;

/// A crop is never smaller than this many pixels (or the photo itself).
const _leastPixels = 64.0;

Offset _turn(Offset p, double angle) {
  final c = math.cos(angle), s = math.sin(angle);
  return Offset(p.dx * c - p.dy * s, p.dx * s + p.dy * c);
}

/// An upright frame over a photo turned by [angle] (radians, clockwise).
@immutable
class MediaCrop {
  const MediaCrop({
    required this.centre,
    required this.size,
    this.angle = 0,
    this.ratio,
  });

  MediaCrop.whole(Size photo)
    : this(centre: photo.center(Offset.zero), size: photo);

  final Offset centre;

  /// What was asked for. [ratio] and [angle] can leave less of it ([fit]), and
  /// give it back when they change again.
  final Size size;
  final double angle;

  /// Width / height; null = free.
  final double? ratio;

  MediaCrop copyWith({Offset? centre, Size? size, double? angle}) => MediaCrop(
    centre: centre ?? this.centre,
    size: size ?? this.size,
    angle: angle ?? this.angle,
    ratio: ratio,
  );

  MediaCrop withRatio(double? ratio) =>
      MediaCrop(centre: centre, size: size, angle: angle, ratio: ratio);

  /// [size] cut to [ratio].
  Size get _shaped {
    final r = ratio;
    if (r == null) return size;
    return size.width / size.height > r
        ? Size(size.height * r, size.height)
        : Size(size.width, size.width / r);
  }

  /// Half the box a turned [frame] needs, along the photo's own sides.
  Offset _reach(Size frame) {
    final c = math.cos(angle).abs(), s = math.sin(angle).abs();
    return Offset(
      (frame.width * c + frame.height * s) / 2,
      (frame.width * s + frame.height * c) / 2,
    );
  }

  double _shrink(Size photo) {
    final need = _reach(_shaped);
    return math.min(
      1,
      math.min(photo.width / 2 / need.dx, photo.height / 2 / need.dy),
    );
  }

  /// What is really kept: this shape, as big as the photo allows, with no
  /// corner outside it.
  MediaCrop fit(Size photo) {
    final size = _shaped * _shrink(photo);
    final reach = _reach(size);
    double keep(double v, double reach, double side) =>
        reach * 2 >= side ? side / 2 : v.clamp(reach, side - reach);

    return copyWith(
      size: size,
      centre: Offset(
        keep(centre.dx, reach.dx, photo.width),
        keep(centre.dy, reach.dy, photo.height),
      ),
    );
  }

  /// No corner of this exact frame leaves the photo.
  bool inside(Size photo) {
    final reach = _reach(size);
    const slack = .01; // rounding
    return centre.dx - reach.dx >= -slack &&
        centre.dy - reach.dy >= -slack &&
        centre.dx + reach.dx <= photo.width + slack &&
        centre.dy + reach.dy <= photo.height + slack;
  }

  /// Zoomed in by [by] from here; out only as far as the photo goes.
  MediaCrop zoomed(double by, Size photo) {
    final from = size * _shrink(photo);
    final least = math.min(_leastPixels, _shaped.shortestSide);
    final most = math.max(1.0, (_shaped * _shrink(photo)).shortestSide / least);
    final next = copyWith(size: from / math.min(by, most));
    return next.copyWith(size: next.size * next._shrink(photo));
  }

  /// The photo turned a quarter clockwise, this frame with it.
  MediaCrop turned(Size photo) => MediaCrop(
    centre: rotateMediaPointClockwise(centre, photo),
    size: size.flipped,
    angle: angle,
    ratio: ratio == null ? null : 1 / ratio!,
  );

  bool isWhole(Size photo) {
    final kept = fit(photo).size;
    return angle == 0 &&
        (kept.width - photo.width).abs() < .5 &&
        (kept.height - photo.height).abs() < .5;
  }
}

/// A crop on the screen. Points and [frame] count from the area's middle.
@immutable
class CropView {
  const CropView({
    required this.centre,
    required this.zoom,
    required this.angle,
    required this.frame,
  });

  /// [crop] (already [MediaCrop.fit]) as big as [area] allows.
  factory CropView.of(MediaCrop crop, Size area) {
    final zoom = math.min(
      area.width / crop.size.width,
      area.height / crop.size.height,
    );
    return CropView(
      centre: crop.centre,
      zoom: zoom,
      angle: crop.angle,
      frame: Rect.fromCenter(
        center: Offset.zero,
        width: crop.size.width * zoom,
        height: crop.size.height * zoom,
      ),
    );
  }

  /// The photo point under the middle.
  final Offset centre;

  /// Screen dp per photo pixel.
  final double zoom;
  final double angle;
  final Rect frame;

  CropView withFrame(Rect frame) =>
      CropView(centre: centre, zoom: zoom, angle: angle, frame: frame);

  Offset toPhoto(Offset p) => centre + _turn(p, -angle) / zoom;

  /// The centre that puts photo point [at] under screen point [p].
  Offset centreFor(Offset at, Offset p) => at - _turn(p, -angle) / zoom;

  MediaCrop cropOf(Rect frame, double? ratio) => MediaCrop(
    centre: toPhoto(frame.center),
    size: frame.size / zoom,
    angle: angle,
    ratio: ratio,
  );

  static CropView lerp(CropView a, CropView b, double t) => CropView(
    centre: Offset.lerp(a.centre, b.centre, t)!,
    zoom: ui.lerpDouble(a.zoom, b.zoom, t)!,
    angle: ui.lerpDouble(a.angle, b.angle, t)!,
    frame: Rect.lerp(a.frame, b.frame, t)!,
  );
}

/// [frame] with the handle on [side] (x and y each -1, 0 or 1) moved [by], as
/// far as [allowed] lets it go. It slides along an edge it can't cross.
Rect dragCropFrame(
  Rect frame,
  Offset side,
  Offset by, {
  required double least,
  required bool Function(Rect) allowed,
  double? ratio,
}) {
  double furthest(Rect Function(double t) at) {
    if (allowed(at(1))) return 1;
    var lo = 0.0, hi = 1.0;
    for (var i = 0; i < 16; i++) {
      final mid = (lo + hi) / 2;
      allowed(at(mid)) ? lo = mid : hi = mid;
    }
    return lo;
  }

  if (ratio != null) {
    final grow = (side.dx * by.dx + side.dy * by.dy * ratio) / 2;
    final floor = math.min(math.max(least, least * ratio), frame.width);
    final full = math.max(floor, frame.width + grow) - frame.width;
    Rect at(double t) {
      final w = frame.width + full * t, h = w / ratio;
      final fixed = Offset(
        side.dx < 0 ? frame.right : frame.left,
        side.dy < 0 ? frame.bottom : frame.top,
      );
      return Rect.fromPoints(fixed, fixed + Offset(side.dx * w, side.dy * h));
    }

    return at(furthest(at));
  }

  double bounded(double side, double by, double length) {
    final room = math.max(0.0, length - least);
    return side < 0
        ? math.min(by, room)
        : side > 0
        ? math.max(by, -room)
        : 0;
  }

  final dx = bounded(side.dx, by.dx, frame.width);
  final dy = bounded(side.dy, by.dy, frame.height);
  Rect at(double x, double y) => Rect.fromLTRB(
    frame.left + (side.dx < 0 ? x : 0),
    frame.top + (side.dy < 0 ? y : 0),
    frame.right + (side.dx > 0 ? x : 0),
    frame.bottom + (side.dy > 0 ? y : 0),
  );
  final x = dx * furthest((t) => at(dx * t, 0));
  return at(x, dy * furthest((t) => at(x, dy * t)));
}

/// One pen line, in photo pixels.
class MediaStroke {
  MediaStroke(this.color, this.width, Offset start) : points = [start];

  final Color color;
  final double width;
  final List<Offset> points;
}

Offset rotateMediaPointClockwise(Offset point, Size oldImage) =>
    Offset(oldImage.height - point.dy, point.dx);

Future<ui.Image> rotateMediaImageClockwise(ui.Image image) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..translate(image.height.toDouble(), 0)
    ..rotate(math.pi / 2);
  canvas.drawImage(image, Offset.zero, Paint());
  return recorder.endRecording().toImage(image.height, image.width);
}

/// The photo and its drawing, in photo pixels: the preview and the sent file
/// both come from here.
void paintMediaPhoto(
  Canvas canvas,
  ui.Image image,
  List<MediaStroke> strokes, {
  bool export = false,
}) {
  if (export) {
    // The photo's edge pixels go on past it, so a turned edge can't blend
    // with nothing.
    canvas.drawPaint(
      Paint()
        ..shader = ui.ImageShader(
          image,
          TileMode.clamp,
          TileMode.clamp,
          Matrix4.identity().storage,
          filterQuality: FilterQuality.high,
        ),
    );
  } else {
    canvas.drawImage(
      image,
      Offset.zero,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }
  for (final stroke in strokes) {
    if (stroke.points.length < 2) continue;
    canvas.drawPath(
      Path()..addPolygon(stroke.points, false),
      Paint()
        ..color = stroke.color
        ..strokeWidth = stroke.width
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
  }
}

Future<Uint8List> mediaCropPngBytes({
  required ui.Image image,
  required MediaCrop crop,
  List<MediaStroke> strokes = const [],
}) async {
  final kept = crop.fit(Size(image.width.toDouble(), image.height.toDouble()));
  // Whole pixels, rounded down: part of a pixel would reach past the photo.
  final w = math.max(1, (kept.size.width + 1e-6).floor());
  final h = math.max(1, (kept.size.height + 1e-6).floor());
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  if (kept.angle == 0) {
    // On the pixel grid, so an upright crop stays exact.
    canvas.translate(
      (w / 2 - kept.centre.dx).roundToDouble(),
      (h / 2 - kept.centre.dy).roundToDouble(),
    );
  } else {
    canvas
      ..translate(w / 2, h / 2)
      ..rotate(kept.angle)
      ..translate(-kept.centre.dx, -kept.centre.dy);
  }
  paintMediaPhoto(canvas, image, strokes, export: true);
  final result = await recorder.endRecording().toImage(w, h);
  final bytes = await result.toByteData(format: ui.ImageByteFormat.png);
  result.dispose();
  if (bytes == null) throw StateError('PNG encode failed');
  return bytes.buffer.asUint8List();
}
