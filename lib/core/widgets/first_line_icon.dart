import 'package:flutter/widgets.dart';

/// C24 (round 2): an icon beside text that can wrap sits on the middle of
/// the FIRST line, not of the whole block. Put it in a `Row` with
/// `CrossAxisAlignment.start`, next to text with this [lineHeight].
class FirstLineIcon extends StatelessWidget {
  const FirstLineIcon({super.key, required this.lineHeight, required this.child});

  /// The text's own line height in dp, before the phone's text size.
  final double lineHeight;

  /// An icon no taller than a line at the normal text size.
  final Widget child;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(
      minHeight: MediaQuery.textScalerOf(context).scale(lineHeight),
    ),
    child: Center(widthFactor: 1, heightFactor: 1, child: child),
  );
}
