import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../theme/app_type.dart';
import 'press_scale.dart';

class AppChip extends StatelessWidget {
  const AppChip({
    super.key,
    required this.onTap,
    required this.child,
    this.selected = false,
    this.boxKey,
    this.padding = const EdgeInsets.symmetric(horizontal: 15),
  });
  final VoidCallback onTap;
  final Widget child;
  final bool selected;

  /// Set = no fill or border here: whoever holds the chips draws them, at this
  /// key's place (Home's filters, where the selected one glides).
  final GlobalKey? boxKey;

  /// Less on the side of a picture or an icon than on the text's side.
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return PressScale(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          key: boxKey,
          // 36 tall; grows with large text instead of clipping it.
          constraints: const BoxConstraints(minHeight: 36),
          padding: padding,
          decoration: boxKey != null ? null : BoxDecoration(
            color: selected ? t.accentSoft : t.surface,
            borderRadius: BorderRadius.circular(999),
          ),
          // Drawn on top: a thicker selected border must not widen the chip.
          foregroundDecoration: boxKey != null ? null : BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected ? t.accent : t.line,
              width: selected ? 1.5 : 1,
            ),
          ),
          // merge: keeps the app's own font (Settings → Font).
          child: DefaultTextStyle.merge(
            style: TextStyle(
              fontSize: AppType.footnote,
              fontWeight: FontWeight.w600,
              color: t.ink,
            ),
            // Factors: its own height, also where there is room for more.
            child: Center(widthFactor: 1, heightFactor: 1, child: child),
          ),
        ),
      ),
    );
  }
}
