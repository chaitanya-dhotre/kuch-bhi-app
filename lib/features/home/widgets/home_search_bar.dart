import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/search_field.dart';

/// Home search pill, docked at the bottom of Home (D-1, Raycast look).

/// The pill's height; the new-chat button beside it is the same size.
const double kHomeBarHeight = kSearchHeight;

// Search icon 18.5 dp in, text at 48 dp, open or closed.
const double _iconInset = 18.5;
const double _iconGap = 10.5;

///
/// Search is deliberately owned by HomeScreen so filtering remains ephemeral
/// and can keep the list's scroll position. This widget only owns the pill's
/// focus/text affordances.
class HomeSearchBar extends StatefulWidget {
  const HomeSearchBar({
    super.key,
    required this.controller,
    required this.focusNode,
    this.onChanged,
    this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onClear;

  @override
  State<HomeSearchBar> createState() => _HomeSearchBarState();
}

class _HomeSearchBarState extends State<HomeSearchBar> {
  late bool _hasText;
  late bool _hasFocus;

  @override
  void initState() {
    super.initState();
    _hasText = widget.controller.text.isNotEmpty;
    _hasFocus = widget.focusNode.hasFocus;
    widget.controller.addListener(_handleTextChanged);
    widget.focusNode.addListener(_handleFocusChanged);
  }

  @override
  void didUpdateWidget(covariant HomeSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handleTextChanged);
      widget.controller.addListener(_handleTextChanged);
      _hasText = widget.controller.text.isNotEmpty;
    }
    if (!identical(oldWidget.focusNode, widget.focusNode)) {
      oldWidget.focusNode.removeListener(_handleFocusChanged);
      widget.focusNode.addListener(_handleFocusChanged);
      _hasFocus = widget.focusNode.hasFocus;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleTextChanged);
    widget.focusNode.removeListener(_handleFocusChanged);
    super.dispose();
  }

  void _handleTextChanged() {
    final hasText = widget.controller.text.isNotEmpty;
    if (hasText == _hasText || !mounted) return;
    setState(() => _hasText = hasText);
  }

  void _handleFocusChanged() {
    if (!mounted) return;
    final hasFocus = widget.focusNode.hasFocus;
    if (hasFocus == _hasFocus) return;
    setState(() => _hasFocus = hasFocus);
  }

  void _clear() {
    widget.controller.clear();
    widget.onChanged?.call('');
    widget.onClear?.call();
    widget.focusNode.requestFocus();
  }

  void _requestFocus() {
    // The closed pill does not contain the TextField yet, so its FocusNode is
    // unattached on the first tap. Reveal the field first, then focus it once
    // the new element is mounted.
    if (!_hasFocus) setState(() => _hasFocus = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.focusNode.requestFocus();
    });
  }

  Widget _buildField(BuildContext context, ColorTokens t) {
    return TextField(
      controller: widget.controller,
      focusNode: widget.focusNode,
      onChanged: widget.onChanged,
      // A tap anywhere else (list, chips, header) closes the keyboard.
      onTapOutside: (_) => widget.focusNode.unfocus(),
      cursorColor: t.accent,
      textInputAction: TextInputAction.search,
      textAlignVertical: TextAlignVertical.center,
      style: TextStyle(
        fontSize: AppType.body,
        height: 22 / AppType.body,
        // Even leading: the glyphs sit in the middle of the line, not high.
        leadingDistribution: TextLeadingDistribution.even,
        color: t.ink,
      ),
      decoration: InputDecoration(
        hintText: 'Search chats',
        hintStyle: TextStyle(
          fontSize: AppType.body,
          height: 22 / AppType.body,
          leadingDistribution: TextLeadingDistribution.even,
          color: t.inkFaint,
        ),
        border: InputBorder.none,
        isDense: true,
        contentPadding: EdgeInsets.zero,
        // Same icon and text x as the closed pill, so focusing moves nothing.
        prefixIcon: const ExcludeSemantics(
          child: Padding(
            // The field adds 4 dp after its prefix itself.
            padding: EdgeInsets.only(left: _iconInset, right: _iconGap - 4),
            child: Icon(AppIcons.search, size: 19),
          ),
        ),
        prefixIconColor: t.inkFaint,
        prefixIconConstraints: const BoxConstraints(
          minWidth: 44,
          minHeight: 40,
        ),
        // A2: 48 wide × the pill's full height.
        // The x stays where the 40 dp box drew it (centre 20 from the edge).
        suffixIcon: _hasText
            ? Semantics(
                button: true,
                label: 'Clear search',
                child: SizedBox(
                  width: 48,
                  height: kHomeBarHeight,
                  child: IconButton(
                    onPressed: _clear,
                    tooltip: 'Clear search',
                    padding: EdgeInsets.zero,
                    alignment: const Alignment(4 / 15, 0),
                    constraints: const BoxConstraints.tightFor(
                      width: 48,
                      height: kHomeBarHeight,
                    ),
                    icon: const Icon(AppIcons.close, size: 18),
                  ),
                ),
              )
            : null,
        suffixIconColor: t.inkFaint,
        suffixIconConstraints: const BoxConstraints(
          minWidth: 48,
          minHeight: kHomeBarHeight,
        ),
      ),
    );
  }

  Widget _buildClosedPill(BuildContext context, ColorTokens t) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: _requestFocus,
      child: Row(
        children: [
          ExcludeSemantics(
            child: Icon(AppIcons.search, size: 19, color: t.inkFaint),
          ),
          const SizedBox(width: _iconGap),
          Text(
            'Search chats',
            style: TextStyle(
              fontSize: AppType.body,
              height: 22 / AppType.body,
              leadingDistribution: TextLeadingDistribution.even,
              color: t.inkFaint,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Semantics(
      textField: true,
      label: 'Search chats',
      child: SizedBox(
        width: double.infinity,
        child: AnimatedContainer(
          duration: motionOf(context, WarmPopTokens.motionFast),
          curve: WarmPopTokens.curveEnter,
          height: kHomeBarHeight,
          // The open field is 40 tall; centred, its text sits mid-pill.
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(999),
            // Floats over the list's end.
            boxShadow: WarmPopTokens.cardShadow(t.shadow),
            border: Border.all(
              color: _hasFocus ? t.accent : t.line,
              width: _hasFocus ? 1.5 : 1,
            ),
          ),
          child: _hasFocus || _hasText
              ? _buildField(context, t)
              : Padding(
                  padding: const EdgeInsets.only(left: _iconInset, right: 18),
                  child: _buildClosedPill(context, t),
                ),
        ),
      ),
    );
  }
}
