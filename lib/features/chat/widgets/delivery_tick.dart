import 'package:flutter/material.dart';

import '../../../core/theme/tokens.dart';
import '../../../core/widgets/busy_spinner.dart';

/// Canonical delivery-state indicator used by chat surfaces.
class DeliveryTick extends StatelessWidget {
  const DeliveryTick({super.key, required this.status, this.size = 13});

  final String status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final normalizedStatus = status == 'pending' ? 'queued' : status;

    // Motion C4: a status change cross-fades over motionFast, no bounce.
    final Widget icon = switch (normalizedStatus) {
      'sending' => BusySpinner(size: size, strokeWidth: 2, color: t.inkFaint),
      'sent' => Icon(Icons.check, size: size, color: t.inkSoft),
      // D-12: delivered at full inkSoft; read in a per-theme blue.
      'delivered' => Icon(Icons.done_all, size: size, color: t.inkSoft),
      'read' => Icon(
        Icons.done_all,
        size: size,
        color: Theme.of(context).brightness == Brightness.dark
            ? WarmPopTokens.readTickDark
            : WarmPopTokens.readTick,
      ),
      'failed' => Icon(Icons.warning_amber_rounded, size: size, color: t.error),
      'queued' => Icon(Icons.schedule, size: size, color: t.inkFaint),
      _ => Icon(Icons.schedule, size: size, color: t.inkFaint),
    };
    return AnimatedSwitcher(
      duration: motionOf(context, WarmPopTokens.motionFast),
      child: KeyedSubtree(key: ValueKey(normalizedStatus), child: icon),
    );
  }
}
