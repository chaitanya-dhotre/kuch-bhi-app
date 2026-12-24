import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../theme/app_type.dart';
import 'first_line_icon.dart';

class SettingsTile extends StatelessWidget {
  const SettingsTile(
      {super.key,
      required this.icon,
      required this.title,
      this.subtitle,
      this.subtitleWidget,
      this.onTap,
      this.trailing,
      this.destructive = false});
  final IconData icon;
  final String title;
  final String? subtitle;

  /// In place of [subtitle] when the line needs its own layout.
  final Widget? subtitleWidget;
  final VoidCallback? onTap;
  final Widget? trailing;

  /// Registry R10a: an error ICON in the well with an INK title (error-
  /// coloured text fails 4.5:1 on light surfaces — foundation C4).
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final sub = TextStyle(
      fontSize: AppType.footnote,
      height: 18 / AppType.footnote,
      color: t.inkSoft,
    );
    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 56),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              // The well lines up with the title when the lines under it wrap;
              // a short text sits in the middle of the well.
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FirstLineIcon(
                      lineHeight: 22,
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: t.surface2,
                          borderRadius: BorderRadius.circular(
                            WarmPopTokens.radiusSm,
                          ),
                        ),
                        child: Icon(
                          icon,
                          size: 20,
                          color: destructive ? t.error : t.ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 36),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              style: TextStyle(
                                fontSize: AppType.body,
                                height: 22 / AppType.body,
                                fontWeight: FontWeight.w600,
                                color: destructive ? t.ink : null,
                              ),
                            ),
                            if (subtitleWidget != null)
                              DefaultTextStyle.merge(
                                style: sub,
                                child: subtitleWidget!,
                              )
                            else if (subtitle != null)
                              Text(subtitle!, style: sub),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      ),
    );
  }
}

/// Registry R10b: grouped rows — surface, radiusMd, 1px line dividers.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Material(
      color: t.surface,
      clipBehavior: Clip.antiAlias,
      borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
      child: Column(
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: t.line),
            children[i],
          ],
        ],
      ),
    );
  }
}
