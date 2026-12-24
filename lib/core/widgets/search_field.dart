import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../../core/theme/tokens.dart';
import '../theme/app_icons.dart';
import '../theme/app_type.dart';

/// Every search field is as tall as Home's, and so is a round button beside
/// one.
const double kSearchHeight = 52;

/// What one line of [searchTextStyle] needs above and below to be
/// [kSearchHeight] tall at any text size.
double searchFieldPad(BuildContext context) =>
    math.max(0, (kSearchHeight - MediaQuery.textScalerOf(context).scale(22)) / 2);

/// Even leading: the letters sit in the middle of the line, not high.
TextStyle searchTextStyle(Color color) => TextStyle(
  fontSize: AppType.body,
  height: 22 / AppType.body,
  leadingDistribution: TextLeadingDistribution.even,
  color: color,
);

class SearchField extends StatelessWidget {
  const SearchField(
      {super.key, required this.onChanged, this.hint, this.controller});
  final ValueChanged<String> onChanged;
  final String? hint;
  final TextEditingController? controller;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final corners = BorderRadius.circular(kSearchHeight / 2);
    return DecoratedBox(
      // It floats over a list, like Home's.
      decoration: BoxDecoration(
        borderRadius: corners,
        boxShadow: WarmPopTokens.cardShadow(t.shadow),
      ),
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        style: searchTextStyle(t.ink),
        decoration: InputDecoration(
          hintText: hint ?? 'Search',
          hintStyle: searchTextStyle(t.inkFaint),
          prefixIcon: Icon(AppIcons.search, color: t.inkFaint, size: 19),
          filled: true,
          fillColor: t.surface,
          contentPadding: EdgeInsets.symmetric(
            horizontal: 16,
            vertical: searchFieldPad(context),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: corners,
            borderSide: BorderSide(color: t.line),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: corners,
            borderSide: BorderSide(color: t.accent, width: 1.5),
          ),
        ),
      ),
    );
  }
}
