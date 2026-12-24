import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../theme/app_icons.dart';
import '../theme/app_type.dart';
import 'first_line_icon.dart';

/// Floating snackbar with the Warm Pop treatment. [error] shows an error
/// stripe (t.error) instead of the neutral ink surface.
///
/// W17 (D-9): [onUndo] adds an Undo button and holds the toast 5 s. The
/// SnackBar is a live region, so TalkBack reads it, and under TalkBack a
/// toast with an action stays until it is used or swiped away.
void showToast(
  BuildContext context,
  String message, {
  bool error = false,
  VoidCallback? onUndo,
}) {
  final t = context.t;
  ScaffoldMessenger.of(context)
    ..clearSnackBars()
    ..showSnackBar(SnackBar(
      backgroundColor: t.surface,
      elevation: 2,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        side: BorderSide(
            color: error ? t.error : t.line,
            width: error ? 1.5 : 1),
      ),
      content: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (error) ...[
            FirstLineIcon(
              lineHeight: 22,
              child: Icon(AppIcons.error, color: t.error, size: 18),
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(message,
                style: TextStyle(fontSize: AppType.subheadline, height: 22 / AppType.subheadline, color: t.ink)),
          ),
        ],
      ),
      action: onUndo == null
          ? null
          : SnackBarAction(
              key: const Key('toast-undo'),
              label: 'Undo',
              textColor: t.accent,
              onPressed: onUndo,
            ),
      duration: Duration(seconds: onUndo == null ? 3 : 5),
      // Flutter makes a toast with an action stay until tapped (persist
      // defaults to true); only TalkBack users need it to wait.
      persist: MediaQuery.accessibleNavigationOf(context),
    ));
}
