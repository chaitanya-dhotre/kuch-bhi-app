import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_chip.dart';
import '../../../core/widgets/hit_pad.dart';

/// Widget sweep D-1: the Home list filters under the search field.
enum HomeFilter {
  all('All', 'All chats'),
  unread('Unread', 'Unread chats'),
  groups('Groups', 'Group chats');

  const HomeFilter(this.label, this.semanticsLabel);
  final String label;
  final String semanticsLabel;
}

/// All / Unread / Groups. One is always on; tapping filters the list
/// without typing. Each chip is drawn 36 dp tall (R4) and touched 48 dp
/// tall: the row is 48 dp and [HitPad] takes the 6 dp above and below.
///
/// The marigold pill glides to the chip that was tapped (wave 6); the chips
/// and their words never move.
class HomeFilterChips extends StatefulWidget {
  const HomeFilterChips({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final HomeFilter value;
  final ValueChanged<HomeFilter> onChanged;

  @override
  State<HomeFilterChips> createState() => _HomeFilterChipsState();
}

class _HomeFilterChipsState extends State<HomeFilterChips>
    with SingleTickerProviderStateMixin {
  final _row = GlobalKey();
  final _boxes = [for (final _ in HomeFilter.values) GlobalKey()];

  /// Where the pill is: 0 = on the first chip, 1.5 = between the next two.
  late final _at = AnimationController.unbounded(
    vsync: this,
    value: widget.value.index.toDouble(),
  );

  @override
  void didUpdateWidget(HomeFilterChips old) {
    super.didUpdateWidget(old);
    if (old.value == widget.value) return;
    final to = widget.value.index.toDouble();
    if (MediaQuery.disableAnimationsOf(context)) {
      _at.value = to;
      return;
    }
    _at.animateWith(
      SpringSimulation(
        WarmPopTokens.springGlide,
        _at.value,
        to,
        _at.velocity,
        snapToEnd: true,
      ),
    );
  }

  @override
  void dispose() {
    _at.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: CustomPaint(
          key: _row,
          painter: _ChipsPainter(_at, _row, _boxes, context.t),
          child: Row(
            children: [
              for (final f in HomeFilter.values) ...[
                if (f != HomeFilter.values.first) const SizedBox(width: 8),
                Semantics(
                  key: ValueKey('home-filter-${f.name}'),
                  button: true,
                  selected: f == widget.value,
                  inMutuallyExclusiveGroup: true,
                  label: f.semanticsLabel,
                  excludeSemantics: true,
                  onTap: () => widget.onChanged(f),
                  // The pad only works inside its parents' bounds, so the
                  // 48 dp box sits above it (see HitPad).
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Center(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: HitPad(
                        vertical: 6,
                        child: AppChip(
                          boxKey: _boxes[f.index],
                          onTap: () => widget.onChanged(f),
                          child: Text(f.label),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The chips' fills and borders as R4 draws them, with the pill over them and
/// under the words. A pressed chip's box is a little smaller, and so are they.
class _ChipsPainter extends CustomPainter {
  _ChipsPainter(this.at, this.row, this.boxes, this.t) : super(repaint: at);

  final Animation<double> at;
  final GlobalKey row;
  final List<GlobalKey> boxes;
  final ColorTokens t;

  void _chip(Canvas canvas, Rect rect, Color fill, Color line, double width) {
    final shape = RRect.fromRectAndRadius(rect, Radius.circular(rect.height));
    canvas
      ..drawRRect(shape, Paint()..color = fill)
      ..drawRRect(
        shape.deflate(width / 2),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..color = line,
      );
  }

  @override
  void paint(Canvas canvas, Size size) {
    final origin = row.currentContext!.findRenderObject();
    final chips = [
      for (final key in boxes)
        if (key.currentContext?.findRenderObject() case final RenderBox box)
          MatrixUtils.transformRect(
            box.getTransformTo(origin),
            Offset.zero & box.size,
          ),
    ];
    for (final rect in chips) {
      _chip(canvas, rect, t.surface, t.line, 1);
    }
    final i = at.value.floor().clamp(0, chips.length - 2);
    final pill = Rect.lerp(chips[i], chips[i + 1], at.value - i)!;
    _chip(canvas, pill, t.accentSoft, t.accent, 1.5);
  }

  @override
  bool shouldRepaint(_ChipsPainter old) => old.t != t;
}
