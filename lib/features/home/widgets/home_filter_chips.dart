import 'package:flutter/material.dart';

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
class HomeFilterChips extends StatelessWidget {
  const HomeFilterChips({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final HomeFilter value;
  final ValueChanged<HomeFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final f in HomeFilter.values) ...[
              if (f != HomeFilter.values.first) const SizedBox(width: 8),
              Semantics(
                key: ValueKey('home-filter-${f.name}'),
                button: true,
                selected: f == value,
                inMutuallyExclusiveGroup: true,
                label: f.semanticsLabel,
                excludeSemantics: true,
                onTap: () => onChanged(f),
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
                        selected: f == value,
                        onTap: () => onChanged(f),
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
    );
  }
}
