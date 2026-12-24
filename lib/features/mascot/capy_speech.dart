import 'package:flutter/material.dart';

import '../../core/theme/app_type.dart';
import '../../core/theme/tokens.dart';

/// C36: what the capybara under it says. Only a title that would stand there
/// anyway, in an empty chat and while chats are restored; never an error.
class CapySpeech extends StatelessWidget {
  const CapySpeech(this.text, {super.key, this.leading});

  final String text;
  final Widget? leading;

  /// How far the tail hangs below the box.
  static const double tail = 7;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return CustomPaint(
      painter: _BubblePainter(t.surface, t.line),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 8 + tail),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 6)],
            Flexible(
              child: Text(
                text,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: AppType.body,
                  height: 22 / AppType.body,
                  fontWeight: FontWeight.w600,
                  color: t.ink,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BubblePainter extends CustomPainter {
  const _BubblePainter(this.fill, this.line);

  final Color fill;
  final Color line;

  @override
  void paint(Canvas canvas, Size size) {
    final box = Rect.fromLTWH(.5, .5, size.width - 1, size.height - CapySpeech.tail - 1);
    final x = size.width / 2, y = box.bottom;
    final path = Path.combine(
      PathOperation.union,
      Path()..addRRect(RRect.fromRectAndRadius(box, const Radius.circular(WarmPopTokens.radiusBubble))),
      Path()
        ..moveTo(x - 8, y - 1)
        ..lineTo(x, y + CapySpeech.tail)
        ..lineTo(x + 8, y - 1)
        ..close(),
    );
    canvas
      ..drawPath(path, Paint()..color = fill)
      ..drawPath(
        path,
        Paint()
          ..color = line
          ..style = PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round,
      );
  }

  @override
  bool shouldRepaint(_BubblePainter old) => old.fill != fill || old.line != line;
}
