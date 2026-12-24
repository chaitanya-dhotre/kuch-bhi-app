import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import 'busy_spinner.dart';
import 'press_scale.dart';

/// Registry R3 (calm-rest A3): primary = the one main action; tonal = a
/// main action that repeats per row or card; secondary; text; danger = an
/// irreversible action: error border, ink label (foundation C4: white or
/// ink on the error fill is under 4.5:1).
enum AppButtonVariant { primary, tonal, secondary, text, danger }

class AppButton extends StatelessWidget {
  const AppButton({
    super.key,
    required this.onPressed,
    required this.child,
    this.variant = AppButtonVariant.primary,
    this.busy = false,
    this.expanded = false,
    this.radius = WarmPopTokens.radiusMd,
  });
  final VoidCallback? onPressed;
  final Widget child;
  final AppButtonVariant variant;
  final bool busy;
  final bool expanded;

  /// Inside a rounder surface: that one's radius less the gap to it.
  final double radius;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final enabled = onPressed != null && !busy;
    // The busy ring takes the label's colour, never accent on an accent fill.
    final label = variant == AppButtonVariant.primary ? t.onAccent : t.ink;
    final content = busy ? BusySpinner(color: label) : child;
    // A button's textStyle replaces the theme's, so it must name the app font.
    final base = Theme.of(context).textTheme.labelLarge!.copyWith(
      color: enabled ? null : t.inkFaint, // disabled: inkFaint on surface2
    );

    final Widget button = switch (variant) {
      AppButtonVariant.primary => FilledButton(
        onPressed: enabled ? onPressed : null,
        style: FilledButton.styleFrom(
          backgroundColor: t.accent,
          foregroundColor: t.onAccent,
          disabledBackgroundColor: t.surface2,
          minimumSize: const Size(0, 48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
          ),
          textStyle: base,
        ),
        child: content,
      ),
      AppButtonVariant.tonal => FilledButton(
        onPressed: enabled ? onPressed : null,
        style: FilledButton.styleFrom(
          backgroundColor: t.bubbleMine,
          foregroundColor: t.ink,
          disabledBackgroundColor: t.surface2,
          minimumSize: const Size(0, 48),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
          ),
          textStyle: base,
        ),
        child: content,
      ),
      AppButtonVariant.secondary => OutlinedButton(
        onPressed: enabled ? onPressed : null,
        style: OutlinedButton.styleFrom(
          backgroundColor: t.surface,
          foregroundColor: t.ink,
          disabledForegroundColor: t.inkFaint,
          disabledBackgroundColor: t.surface2,
          minimumSize: const Size(0, 48),
          side: BorderSide(color: enabled ? t.line : t.surface2, width: 1.5),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
          ),
          textStyle: base,
        ),
        child: content,
      ),
      AppButtonVariant.danger => OutlinedButton(
        onPressed: enabled ? onPressed : null,
        style: OutlinedButton.styleFrom(
          backgroundColor: t.surface,
          foregroundColor: t.ink,
          disabledForegroundColor: t.inkFaint,
          disabledBackgroundColor: t.surface2,
          minimumSize: const Size(0, 48),
          side: BorderSide(color: enabled ? t.error : t.surface2, width: 1.5),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(radius),
          ),
          textStyle: base,
        ),
        child: content,
      ),
      AppButtonVariant.text => TextButton(
        onPressed: enabled ? onPressed : null,
        style: TextButton.styleFrom(
          foregroundColor: t.ink,
          disabledForegroundColor: t.inkFaint,
          minimumSize: const Size(0, 40),
          textStyle: base,
        ),
        child: content,
      ),
    };
    final pressed = PressScale(enabled: enabled, child: button);
    return expanded
        ? SizedBox(width: double.infinity, child: pressed)
        : pressed;
  }
}
