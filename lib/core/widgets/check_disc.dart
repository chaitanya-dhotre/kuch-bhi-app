import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/tokens.dart';

/// C1: selected = accent fill + onAccent tick; otherwise a 2px line ring.
class CheckDisc extends StatelessWidget {
  const CheckDisc({super.key, required this.selected});
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return ExcludeSemantics(
      child: AnimatedContainer(
        duration: motionOf(context, WarmPopTokens.motionFast),
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? t.accent : null,
          border: selected ? null : Border.all(color: t.line, width: 2),
        ),
        child: selected ? Icon(AppIcons.check, size: 16, color: t.onAccent) : null,
      ),
    );
  }
}
