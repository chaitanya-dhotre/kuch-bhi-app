import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/tokens.dart';

/// The small icon that stands for a message type wherever one is named in a
/// single line: Home, the pinned bar, a reply's quote. Null = text.
IconData? kindIcon(String type) => switch (type) {
  'image' => AppIcons.camera,
  'video' => AppIcons.video,
  'voice' => AppIcons.mic,
  'document' => AppIcons.documentText,
  'sticker' => AppIcons.emoji,
  'album' => AppIcons.photos,
  _ => null,
};

/// A message named by its type: our icon and a word, never an emoji, which
/// looks different on every phone (round 2 C19, C23).
class KindLabel extends StatelessWidget {
  const KindLabel(this.icon, this.text, {super.key, required this.style});

  final IconData? icon;
  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final label = Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
    if (icon == null) return label;
    final size = MediaQuery.textScalerOf(context).scale(style.fontSize!);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: size, color: style.color ?? context.t.inkSoft),
        const SizedBox(width: 4),
        Flexible(child: label),
      ],
    );
  }
}
