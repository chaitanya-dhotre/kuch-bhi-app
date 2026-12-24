import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../theme/app_type.dart';
import '../constants/app_strings.dart';
import '../theme/app_icons.dart';
import 'first_line_icon.dart';

/// Inline status strip (offline, syncing, key waiting…). Optional retry.
class StatusBanner extends StatelessWidget {
  const StatusBanner({
    super.key,
    required this.message,
    this.leading,
    this.onRetry,
    this.actionLabel,
    this.onAction,
  });
  final String message;
  /// An 18 dp icon; it sits on the message's first line.
  final Widget? leading;
  final VoidCallback? onRetry;

  /// R12a (key-change warning): a labelled action instead of Retry.
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: t.accentSoft,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        // Calm-rest A1: no marigold edge; icons passed in take accentText.
        border: Border.all(color: t.line, width: 1),
      ),
      child: Row(
        children: [
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (leading != null) ...[
                  FirstLineIcon(lineHeight: 18, child: leading!),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    message,
                    style: TextStyle(
                      fontSize: AppType.footnote,
                      height: 18 / AppType.footnote,
                      fontWeight: FontWeight.w600,
                      color: t.ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (onRetry != null)
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                  foregroundColor: t.ink,
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 8)),
              child: const Text('Retry',
                  style: TextStyle(fontSize: AppType.footnote, fontWeight: FontWeight.w600)),
            ),
          if (onAction != null && actionLabel != null)
            TextButton(
              onPressed: onAction,
              style: TextButton.styleFrom(
                  foregroundColor: t.ink,
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 12)),
              child: Text(actionLabel!,
                  style: const TextStyle(
                      fontSize: AppType.subheadline, fontWeight: FontWeight.w600)),
            ),
        ],
      ),
    );
  }
}

/// "You're offline" on a page whose buttons need the server.
class OfflineNote extends StatelessWidget {
  const OfflineNote({
    super.key,
    required this.visible,
    this.padding = const EdgeInsets.fromLTRB(12, 4, 12, 4),
  });

  final bool visible;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
    duration: motionOf(context, WarmPopTokens.motionBase),
    child: visible
        ? Padding(
            padding: padding,
            child: StatusBanner(
              message: kOfflineActionsCopy,
              leading: Icon(
                AppIcons.offline,
                size: 18,
                color: context.t.inkSoft,
              ),
            ),
          )
        : const SizedBox.shrink(),
  );
}
