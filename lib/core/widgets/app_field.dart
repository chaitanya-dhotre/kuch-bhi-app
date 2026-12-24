import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/app_type.dart';
import '../theme/tokens.dart';
import 'first_line_icon.dart';

/// R13: the shared text-field decoration (page-4 pattern).
InputDecoration appFieldDecoration(
  BuildContext context, {
  String? label,
  String? hint,
  String? helper,
  String? prefixText,
  double radius = WarmPopTokens.radiusMd,
}) {
  final t = context.t;
  OutlineInputBorder border(Color c, [double w = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(radius),
        borderSide: BorderSide(color: c, width: w),
      );
  return InputDecoration(
    labelText: label,
    hintText: hint,
    helperText: helper,
    prefixText: prefixText,
    labelStyle: TextStyle(fontSize: AppType.footnote, color: t.inkSoft),
    hintStyle: TextStyle(fontSize: AppType.body, color: t.inkFaint),
    helperStyle: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft),
    prefixStyle: TextStyle(fontSize: AppType.body, color: t.inkSoft),
    counterStyle: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft),
    errorStyle: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.ink),
    errorMaxLines: 2,
    prefixIconConstraints: const BoxConstraints(),
    enabledBorder: border(t.line),
    border: border(t.line),
    focusedBorder: border(t.accent, 1.5),
    errorBorder: border(t.error),
    focusedErrorBorder: border(t.error, 1.5),
    disabledBorder: border(t.line),
  );
}

/// Keeps the room of the largest of [texts] around [child], at any width and
/// text size, so a text that comes and goes never moves what is around it.
/// The copies are drawn by [RichText], unpainted and unread.
class KeepRoom extends StatelessWidget {
  const KeepRoom({
    super.key,
    required this.texts,
    required this.style,
    this.indent = 0,
    required this.child,
  });

  final List<String> texts;
  final TextStyle style;

  /// Space before each text (an error's icon).
  final double indent;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(this.style);
    return Stack(
      children: [
        for (final text in texts)
          Visibility.maintain(
            visible: false,
            child: ExcludeSemantics(
              child: Padding(
                padding: EdgeInsetsDirectional.only(start: indent),
                child: RichText(
                  textScaler: MediaQuery.textScalerOf(context),
                  text: TextSpan(text: text, style: style),
                ),
              ),
            ),
          ),
        child,
      ],
    );
  }
}

/// R13 error line: ink 13/18 with a leading error icon (error-coloured text
/// fails contrast, foundation C4). Pass as `InputDecoration.error`; it is a
/// live region so the message is announced.
Widget appFieldError(BuildContext context, String message) {
  final t = context.t;
  return Semantics(
    liveRegion: true,
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FirstLineIcon(
          lineHeight: 18,
          child: Icon(AppIcons.error, size: 16, color: t.error),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(message,
              style: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.ink)),
        ),
      ],
    ),
  );
}
