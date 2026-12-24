import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_sheet.dart';
import 'expiry_badge.dart' show ChatBubbleGeometry;

/// Round 2 (C16, C21): why something in the chat can't be shown. The natural
/// place for a "Learn more" link once the help pages exist.
Future<void> showWhySheet(
  BuildContext context, {
  required String title,
  required String why,
}) => showAppSheet<void>(
  context: context,
  builder: (context) => AppSheetChrome(
    title: title,
    children: [
      Text(
        why,
        style: TextStyle(fontSize: AppType.subheadline, height: 22 / AppType.subheadline, color: context.t.ink),
      ),
      const SizedBox(height: 8),
    ],
  ),
);

/// Media that will never load here: gone from the server with no copy on this
/// phone, or locked. A short label; a tap says why.
class MediaEndedNote extends StatelessWidget {
  /// [what] is a row label ("Photo"). The dates are the item's own.
  MediaEndedNote.gone(
    String what, {
    super.key,
    this.inline = false,
    this.explain = true,
    this.ink,
    DateTime? sentAt,
    DateTime? expiresAt,
  }) : label = mediaGoneCopy(what),
       spoken = mediaGoneCopy(what),
       why = mediaGoneWhyCopy(what, sentAt: sentAt, expiresAt: expiresAt),
       // Never a clock: that means disappearing messages, or a message still
       // waiting to be sent (C17).
       glyph = switch (what) {
         kMediaRowPhotoLabel => AppIcons.photoGone,
         kMediaRowVideoLabel => AppIcons.videoGone,
         _ => AppIcons.info,
       };

  /// [failedCheck]: the file isn't the one that was sent, so no missing key.
  const MediaEndedNote.locked(
    String what, {
    super.key,
    required bool failedCheck,
    this.inline = false,
    this.explain = true,
    this.ink,
  }) : label = kMediaCantOpenCopy,
       spoken = '$what. $kMediaCantOpenCopy',
       why = failedCheck ? kCouldNotCheckCopy : kCantOpenWhyCopy,
       glyph = AppIcons.lock;

  final String label;
  final String spoken;
  final String why;
  final IconData glyph;

  /// A left-aligned row, for full-width voice and document bubbles.
  final bool inline;

  /// False on an album tile: there a tap opens the album.
  final bool explain;

  /// Null = the soft ink of a surface.
  final Color? ink;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final ink = this.ink ?? t.inkSoft;
    final icon = Icon(glyph, color: ink, size: 20);
    final Widget content = inline
        ? Row(
            children: [
              SizedBox.square(
                dimension: ChatBubbleGeometry.leadingSize,
                child: icon,
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    color: ink,
                    fontSize: AppType.footnote,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          )
        : Center(
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: LayoutBuilder(
                builder: (context, box) => FittedBox(
                  // A fixed-height photo slot at 200% text: shrink, never clip.
                  fit: BoxFit.scaleDown,
                  child: ConstrainedBox(
                    // Wraps on a narrow album tile, but never inside a word.
                    constraints: BoxConstraints(
                      maxWidth: math.max(
                        math.min(box.maxWidth, 160),
                        MediaQuery.textScalerOf(context).scale(60),
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        icon,
                        const SizedBox(height: 5),
                        Text(
                          label,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: t.inkSoft,
                            fontSize: AppType.caption1,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
    final onTap = explain
        ? () => unawaited(showWhySheet(context, title: label, why: why))
        : null;
    return Semantics(
      button: explain,
      label: spoken,
      excludeSemantics: true,
      onTap: onTap, // excludeSemantics drops the detector's own tap
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: content,
      ),
    );
  }
}
