import 'package:flutter/material.dart';

import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_field.dart';

/// The auth screens' field: focus/action/validator wiring on the R13
/// decoration. Validator and server ([errorText]) errors render through
/// `appFieldError` (icon + ink text, live region), never error-red text.
class AuthTextField extends StatefulWidget {
  const AuthTextField({
    super.key,
    required this.controller,
    required this.label,
    this.focusNode,
    this.keyboardType,
    this.textInputAction,
    this.readOnly = false,
    this.obscureText = false,
    this.suffixIcon,
    this.helperText,
    this.prefixText,
    this.errorText,
    this.autofillHints,
    this.textCapitalization = TextCapitalization.none,
    this.keyField = false,
    this.onChanged,
    this.onEditingComplete,
    this.validator,
    this.live = false,
    this.roomFor = const [],
    this.below,
  });

  final TextEditingController controller;
  final String label;
  final FocusNode? focusNode;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final bool readOnly;
  final bool obscureText;
  final Widget? suffixIcon;
  final String? helperText;
  final String? prefixText;

  /// A server error for this field (D4); wins over the validator's.
  final String? errorText;
  final Iterable<String>? autofillHints;
  final TextCapitalization textCapitalization;

  /// A recovery key or PIN: monospace, no suggestions, no autocorrect.
  final bool keyField;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onEditingComplete;
  final String? Function(String?)? validator;

  /// Sign-up (round 2 C1): the field checks itself when the person leaves it
  /// and then on every change while they fix it. Never while they type for
  /// the first time, and an empty field only on submit. Off elsewhere:
  /// sign-in and the key screens check on submit.
  final bool live;

  /// Every text that can show under the field. Their room is always kept, so
  /// an error moves nothing.
  final List<String> roomFor;

  /// Shown under the field in place of the error text; told whether there is
  /// an error, which the field itself then marks by its border only.
  final Widget Function(bool hasError)? below;

  @override
  State<AuthTextField> createState() => AuthTextFieldState();
}

class AuthTextFieldState extends State<AuthTextField> {
  final _field = GlobalKey<FormFieldState<String>>();
  FocusNode? _ownFocus;
  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());
  bool _checked = false;
  bool _wasEmpty = true;

  @override
  void initState() {
    super.initState();
    _wasEmpty = widget.controller.text.isEmpty;
    if (widget.live) _focus.addListener(_focusChanged);
  }

  @override
  void dispose() {
    if (widget.live) _focus.removeListener(_focusChanged);
    _ownFocus?.dispose();
    super.dispose();
  }

  void _focusChanged() {
    if (!_focus.hasFocus) recheck();
  }

  /// Checks a field that has text. [onlyClear]: only takes an error away (the
  /// other password field is still being typed in).
  void recheck({bool onlyClear = false}) {
    if (widget.controller.text.isEmpty) return;
    if (onlyClear && !(_field.currentState?.hasError ?? false)) return;
    _checked = true;
    _field.currentState?.validate();
  }

  /// Brings the person here to fix a problem.
  void goTo() {
    _focus.requestFocus();
    Scrollable.ensureVisible(
      context,
      // Well clear of a floating row.
      alignment: .3,
      duration: motionOf(context, WarmPopTokens.motionBase),
      curve: WarmPopTokens.curveMove,
    );
  }

  void _changed(FormFieldState<String> field, String v) {
    if (!widget.live) {
      field.didChange(v);
    } else if (v.isEmpty || _wasEmpty) {
      // Starting over is not a mistake yet.
      _checked = false;
      field.clearError();
    } else if (_checked || field.hasError) {
      _checked = true;
      field.validate();
    }
    _wasEmpty = v.isEmpty;
    widget.onChanged?.call(v);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final w = widget;
    return FormField<String>(
      key: _field,
      validator:
          w.validator == null ? null : (_) => w.validator!(w.controller.text),
      builder: (field) {
        final error = w.errorText ?? field.errorText;
        final room = w.roomFor.isNotEmpty;
        final small = TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft);
        Widget keep(Widget child) =>
            KeepRoom(texts: w.roomFor, style: small, indent: 22, child: child);
        var decoration = appFieldDecoration(
          context,
          label: w.label,
          helper: room ? null : w.helperText,
          prefixText: w.prefixText,
        ).copyWith(suffixIcon: w.suffixIcon);
        if (w.below != null) {
          if (error != null) {
            decoration = decoration.copyWith(
              enabledBorder: decoration.errorBorder,
              focusedBorder: decoration.focusedErrorBorder,
            );
          }
        } else {
          decoration = decoration.copyWith(
            helper: room ? keep(Text(w.helperText ?? '', style: small)) : null,
            error: error == null
                ? null
                : room
                ? keep(appFieldError(context, error))
                : appFieldError(context, error),
          );
        }
        final input = TextField(
          controller: w.controller,
          focusNode: w.live ? _focus : w.focusNode,
          keyboardType: w.keyboardType,
          textInputAction: w.textInputAction,
          readOnly: w.readOnly,
          obscureText: w.obscureText,
          autocorrect: !w.keyField && !w.obscureText && w.autofillHints == null,
          enableSuggestions: !w.keyField && !w.obscureText,
          autofillHints: w.readOnly ? null : w.autofillHints,
          textCapitalization: w.textCapitalization,
          onEditingComplete: w.onEditingComplete,
          onChanged: (v) => _changed(field, v),
          // Room for what is under the field above the keyboard, and never
          // behind a floating row.
          scrollPadding: EdgeInsets.fromLTRB(
              20,
              20 + MediaQuery.paddingOf(context).top,
              20,
              w.below != null ? 120 : w.live ? 56 : 20),
          style: TextStyle(
              fontSize: AppType.body,
              height: 22 / AppType.body,
              fontFamily: w.keyField ? 'monospace' : null,
              letterSpacing: w.keyField ? .6 : null,
              color: w.readOnly ? t.inkSoft : t.ink),
          decoration: decoration,
        );
        if (w.below == null) return input;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [input, w.below!(error != null)],
        );
      },
    );
  }
}
