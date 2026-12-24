import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../theme/app_type.dart';

class SectionHeader extends StatelessWidget {
  const SectionHeader(
    this.title, {
    super.key,
    this.count,
    this.top = 24,
    this.start = 16,
  });
  final String title;
  final int? count;

  /// The room above; less under a search field than between two groups.
  final double top;

  /// 28 where the list has no padding of its own, so that every page's labels
  /// start in one line with Settings and Home.
  final double start;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Padding(
      padding: EdgeInsets.fromLTRB(start, top, 16, 8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Wraps instead of overflowing at large text sizes (I2).
            Flexible(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: AppType.caption2,
                  fontWeight: FontWeight.w600,
                  height: 14 / AppType.caption2,
                  letterSpacing: .1,
                  color: t.inkSoft,
                ),
              ),
            ),
            if (count != null) ...[
              const SizedBox(width: 8),
              Container(
                constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: t.surface2,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: AppType.caption2,
                    fontWeight: FontWeight.w600,
                    height: 14 / AppType.caption2,
                    color: t.inkSoft,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
