// Round 2 C9a: how a photo or video that isn't on the phone looks. A strong
// blur and one pill; the arrow turns into ✕ and a ring in the same place, and
// the picture fades to sharp once the full file is here.
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/format_utils.dart';
import '../../media/providers/media_downloads_provider.dart';
import '../message_offline_policy.dart';

/// [file]'s preview as a strong blur. Made once from a few pixels and kept in
/// the image cache, so a scrolling chat never runs a live filter.
@immutable
class BlurredFileImage extends ImageProvider<BlurredFileImage> {
  const BlurredFileImage(this.file);

  final File file;

  @override
  Future<BlurredFileImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    BlurredFileImage key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(load());

  @visibleForTesting
  Future<ImageInfo> load() async {
    final codec = await ui.instantiateImageCodecWithSize(
      await ui.ImmutableBuffer.fromFilePath(file.path),
      getTargetSize: (w, h) => w >= h
          ? const ui.TargetImageSize(width: 40)
          : const ui.TargetImageSize(height: 40),
    );
    final small = (await codec.getNextFrame()).image;
    codec.dispose();
    final from = Size(small.width.toDouble(), small.height.toDouble());
    final to = Offset.zero & from * 4;
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..saveLayer(
        to,
        Paint()
          ..imageFilter = ui.ImageFilter.blur(
            sigmaX: 10,
            sigmaY: 10,
            tileMode: TileMode.clamp,
          ),
      )
      ..drawImageRect(
        small,
        Offset.zero & from,
        to,
        Paint()..filterQuality = FilterQuality.medium,
      )
      ..restore();
    final picture = recorder.endRecording();
    final image = await picture.toImage(to.width.ceil(), to.height.ceil());
    picture.dispose();
    small.dispose();
    return ImageInfo(image: image);
  }

  @override
  bool operator ==(Object other) =>
      other is BlurredFileImage && other.file.path == file.path;

  @override
  int get hashCode => file.path.hashCode;
}

/// A photo or a video's poster: only a blur while [hidden], and faded to
/// sharp when that ends. One that was never hidden just shows.
class MediaReveal extends StatefulWidget {
  const MediaReveal({
    super.key,
    required this.preview,
    required this.hidden,
    required this.broken,
    this.sharp,
    this.fit = BoxFit.cover,
  });

  /// The small copy that came with the message.
  final File preview;

  /// The full file isn't on the phone.
  final bool hidden;

  /// The full photo; null = the preview is all there is to show (a poster).
  final ImageProvider? sharp;
  final Widget broken;
  final BoxFit fit;

  @override
  State<MediaReveal> createState() => _MediaRevealState();
}

class _MediaRevealState extends State<MediaReveal> {
  late bool _blurred = widget.hidden;

  @override
  void didUpdateWidget(MediaReveal old) {
    super.didUpdateWidget(old);
    if (widget.hidden) _blurred = true;
  }

  /// After the frame: with animations off the fade ends while it is built.
  void _sharpNow() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted) setState(() => _blurred = widget.hidden);
  });

  @override
  Widget build(BuildContext context) {
    final preview = Image.file(
      widget.preview,
      fit: widget.fit,
      errorBuilder: (_, __, ___) => widget.broken,
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        if (_blurred)
          Image(
            image: BlurredFileImage(widget.preview),
            fit: widget.fit,
            errorBuilder: (_, __, ___) => widget.broken,
          ),
        if (!widget.hidden && !_blurred && widget.sharp == null)
          preview
        else if (!widget.hidden)
          Image(
            image: widget.sharp ?? FileImage(widget.preview),
            fit: widget.fit,
            // An own photo's file changes once, when it has been shrunk.
            gaplessPlayback: true,
            frameBuilder: (context, child, frame, sync) {
              final ready = sync || frame != null;
              if (!_blurred) return ready ? child : preview;
              return TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: ready ? 1 : 0),
                duration: motionOf(context, WarmPopTokens.motionFast),
                onEnd: ready ? _sharpNow : null,
                builder: (_, v, child) => Opacity(opacity: v, child: child),
                child: child,
              );
            },
            errorBuilder: (_, __, ___) => preview,
          ),
      ],
    );
  }
}

/// "13 MB", or "Download" when an older message never said its size.
String downloadSizeLabel(int? bytes) => bytes == null || bytes <= 0
    ? 'Download'
    : formatFileSize(bytes, bytesUnitSpaced: true).replaceFirst('.0 ', ' ');

/// What a screen reader hears on a picture that isn't here. [what] is "Photo",
/// or an album's "Photo 2 of 5".
String notDownloadedLabel(String what, int? bytes, {bool failed = false}) =>
    [
      what,
      'not downloaded',
      if (!failed && bytes != null && bytes > 0) downloadSizeLabel(bytes),
    ].join(', ') +
    (failed ? '. $kUploadTryAgain' : '. Download');

/// The one control on media that isn't here: ↓ and [label], then ✕ in a ring
/// in the same spot, or ↻ after a failed try. It never changes its place.
class MediaDownloadPill extends StatelessWidget {
  const MediaDownloadPill({
    super.key,
    required this.what,
    required this.label,
    required this.download,
    required this.onStart,
    required this.onCancel,
    this.spoken,
  });

  /// "Photo", "3 photos": the start of the spoken ring label.
  final String what;

  /// Null = a small disc, for the grid in Media & docs.
  final String? label;
  final MediaDownload? download;
  final VoidCallback onStart;
  final VoidCallback onCancel;

  /// Set when the pill is its own button; else the picture around it is, and
  /// a screen reader skips the resting pill.
  final String? spoken;

  @override
  Widget build(BuildContext context) {
    final running = download != null && !download!.failed;
    final failed = download?.failed ?? false;
    final text = failed && label != null ? kUploadTryAgain : label;
    final pill = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: running ? onCancel : onStart,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .6),
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusPill),
              // So the pill has an edge on a black photo too.
              border: Border.all(color: Colors.white.withValues(alpha: .18)),
            ),
            child: Padding(
              padding: text == null
                  ? const EdgeInsets.all(5)
                  : const EdgeInsets.fromLTRB(6, 6, 14, 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox.square(
                    dimension: 28,
                    child: failed
                        ? const Icon(
                            AppIcons.retry,
                            size: 20,
                            color: Colors.white,
                          )
                        : _Glyph(progress: running ? download!.progress : null),
                  ),
                  if (text != null) ...[
                    const SizedBox(width: 6),
                    Text(
                      text,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: AppType.footnote,
                        height: 18 / AppType.footnote,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [ui.FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
    final said = running
        ? '$what, downloading, ${(download!.progress * 100).round()} percent. '
              'Cancel'
        : spoken;
    return said == null
        ? ExcludeSemantics(child: pill)
        : Semantics(
            container: true,
            button: true,
            label: said,
            onTap: running ? onCancel : onStart,
            child: ExcludeSemantics(child: pill),
          );
  }
}

/// The middle of a picture: the pill leaves as the picture turns sharp. A
/// narrow tile at large text shrinks it, never clips.
class MediaPillSlot extends StatelessWidget {
  const MediaPillSlot({super.key, required this.child});
  final Widget? child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: motionOf(context, WarmPopTokens.motionFast),
    child: child == null
        ? const SizedBox.shrink()
        : Center(
            key: ValueKey(child.runtimeType),
            child: FittedBox(fit: BoxFit.scaleDown, child: child),
          ),
  );
}

/// The arrow (null [progress]) and the ✕ in its ring, one drawing: the arrow
/// folds into a line, the line drops to where the ring starts, the ✕ opens.
class _Glyph extends StatelessWidget {
  const _Glyph({required this.progress});
  final double? progress;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(end: progress == null ? 0 : 1),
    duration: motionOf(context, WarmPopTokens.motionBase),
    builder: (context, turn, _) => TweenAnimationBuilder<double>(
      tween: Tween(end: progress ?? 0),
      duration: motionOf(context, WarmPopTokens.motionFast),
      builder: (_, value, __) => CustomPaint(
        painter: MediaRingPainter(turn: turn, value: value),
      ),
    ),
  );
}

class MediaRingPainter extends CustomPainter {
  const MediaRingPainter({
    required this.value,
    this.turn = 1,
    this.cross = true,
  });

  /// 0 = the arrow, 1 = the ring.
  final double turn;
  final double value;

  /// False in the viewer, where nothing is cancelled.
  final bool cross;

  @override
  void paint(Canvas canvas, Size size) {
    final u = size.shortestSide / 28;
    final line = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2 * u
      ..strokeCap = StrokeCap.round;
    canvas.translate(size.width / 2, size.height / 2);
    const r = 12.5;
    final fold = math.min(1.0, turn * 2);
    final open = math.max(0.0, turn * 2 - 1);
    if (fold < 1) {
      final top = ui.lerpDouble(-6, r, fold)! * u;
      final tip = ui.lerpDouble(6, r, fold)! * u;
      final head = 5 * (1 - fold) * u;
      canvas
        ..drawLine(Offset(0, top), Offset(0, tip), line)
        ..drawLine(Offset(0, tip), Offset(-head, tip - head), line)
        ..drawLine(Offset(0, tip), Offset(head, tip - head), line);
      return;
    }
    final ring = Rect.fromCircle(center: Offset.zero, radius: r * u);
    canvas
      ..drawArc(
        ring,
        0,
        math.pi * 2,
        false,
        Paint()
          ..color = Colors.white.withValues(alpha: .28 * open)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2 * u,
      )
      ..drawArc(
        ring,
        math.pi / 2,
        // Never empty: the first bytes can take a moment.
        math.pi * 2 * math.max(.04, value),
        false,
        line,
      );
    if (!cross || open == 0) return;
    final arm = 4.5 * open * u;
    canvas
      ..drawLine(Offset(-arm, -arm), Offset(arm, arm), line)
      ..drawLine(Offset(-arm, arm), Offset(arm, -arm), line);
  }

  @override
  bool shouldRepaint(MediaRingPainter old) =>
      old.turn != turn || old.value != value || old.cross != cross;
}
