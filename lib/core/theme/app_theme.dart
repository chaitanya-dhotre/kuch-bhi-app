import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import '../utils/emoji_fonts.dart';
import 'app_icons.dart';
import 'app_type.dart';
import 'tokens.dart';

/// Every theme as first built. The same choice must give the same object:
/// Flutter takes a new one for a theme change and rebuilds every screen on
/// every frame of a cross-fade.
final _built = <(bool, bool, String?), ThemeData>{};

/// See-through system bars with icons that can be read on a [page] this bright.
SystemUiOverlayStyle systemBarsFor(Brightness page) =>
    (page == Brightness.dark
            ? SystemUiOverlayStyle.light
            : SystemUiOverlayStyle.dark)
        .copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
        );

ThemeData warmPopLight({String? fontFamily}) =>
    _built[(false, false, fontFamily)] ??=
        _build(ColorTokens.light, Brightness.light, fontFamily);

/// AMOLED: Warm Pop on a pure-black ground (preserves the app's existing
/// theme-mode option — matches the legacy AMOLED palette's black surfaces).
ThemeData warmPopDark({bool amoled = false, String? fontFamily}) =>
    _built[(true, amoled, fontFamily)] ??= _build(amoled ? const ColorTokens(
      bg: Colors.black,
      // A raised card needs a surface that differs from the page ground.
      // With bg == surface == pure black the card was invisible (and a
      // black shadow on black gives no elevation cue either) — the card
      // now sits on a near-black surface with a faint light edge.
      surface: Color(0xFF0A0908),
      // Calm-rest A5: the Dark theme's bg, so discs and wells read on black.
      surface2: WarmPopTokens.bgDark,
      ink: WarmPopTokens.inkDark,
      inkSoft: WarmPopTokens.inkSoftDark,
      inkFaint: WarmPopTokens.inkSoftDark,
      line: WarmPopTokens.lineDark,
      accent: WarmPopTokens.accent,
      accentPressed: WarmPopTokens.accentPressed,
      accentSoft: WarmPopTokens.accentSoftDark,
      onAccent: WarmPopTokens.onAccentDark,
      success: WarmPopTokens.success,
      error: WarmPopTokens.error,
      info: WarmPopTokens.info,
      shadow: WarmPopTokens.shadowAmoled,
      bubbleMine: WarmPopTokens.primary900,
      accentText: WarmPopTokens.primary300,
    ) : ColorTokens.dark, Brightness.dark, fontFamily);

final _fallback = ['sans-serif', ...emojiFontFamilies];

/// Every Material text style on [AppType]'s sizes, so a widget that takes one
/// from the theme can't bring in a size of its own. Letters are spaced as the
/// font draws them: Material adds up to half a dp between them.
const _text = TextTheme(
  displayLarge: _title1,
  displayMedium: _title1,
  displaySmall: _title1,
  headlineLarge: _title1,
  headlineMedium: _title1,
  headlineSmall: _title3,
  titleLarge: _title3,
  titleMedium: _strong,
  titleSmall: TextStyle(
    fontSize: AppType.subheadline,
    fontWeight: FontWeight.w600,
    height: 22 / AppType.subheadline,
    letterSpacing: 0,
  ),
  bodyLarge: TextStyle(
    fontSize: AppType.body,
    height: 22 / AppType.body,
    letterSpacing: 0,
  ),
  bodyMedium: TextStyle(
    fontSize: AppType.subheadline,
    height: 22 / AppType.subheadline,
    letterSpacing: 0,
  ),
  bodySmall: TextStyle(
    fontSize: AppType.footnote,
    height: 18 / AppType.footnote,
    letterSpacing: 0,
  ),
  labelLarge: _strong,
  labelMedium: TextStyle(
    fontSize: AppType.caption1,
    fontWeight: FontWeight.w600,
    height: 16 / AppType.caption1,
    letterSpacing: 0,
  ),
  labelSmall: TextStyle(
    fontSize: AppType.caption2,
    fontWeight: FontWeight.w600,
    height: 14 / AppType.caption2,
    letterSpacing: .06,
  ),
);

const _title1 = TextStyle(
  fontSize: AppType.title1,
  fontWeight: FontWeight.w700,
  height: 34 / AppType.title1,
  letterSpacing: -.02,
);
const _title3 = TextStyle(
  fontSize: AppType.title3,
  fontWeight: FontWeight.w700,
  height: 26 / AppType.title3,
  letterSpacing: 0,
);
const _strong = TextStyle(
  fontSize: AppType.body,
  fontWeight: FontWeight.w600,
  height: 22 / AppType.body,
  letterSpacing: 0,
);

ThemeData _build(ColorTokens c, Brightness brightness, String? fontFamily) {
  final scheme = ColorScheme(
    brightness: brightness,
    primary: c.accent,
    onPrimary: c.onAccent,
    secondary: c.accent,
    onSecondary: c.onAccent,
    error: c.error,
    onError: Colors.white,
    surface: c.surface,
    onSurface: c.ink,
    surfaceContainerHighest: c.surface2,
    outline: c.line,
    // A bare Divider() takes this; unset, Material falls back to a near-black line.
    outlineVariant: c.line,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: c.bg,
    extensions: [c],
    // P11: null = system font (default); 'PlusJakartaSans' when chosen (L2).
    fontFamily: fontFamily,
    // Behind the phone's font: only the emoji versions it lacks, loaded at
    // start-up (core/utils/emoji_fonts.dart).
    // 'sans-serif' first: Flutter asks for "Roboto", which Android doesn't have
    // under that name, and with only the emoji font behind it Android picks a
    // font per letter (Source Sans, and digits that sit high).
    fontFamilyFallback: _fallback,
    textTheme: _text,
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: c.accent,
        foregroundColor: c.onAccent,
        minimumSize: const Size(0, 48),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd)),
        textStyle: _text.labelLarge!.copyWith(
          fontFamily: fontFamily,
          fontFamilyFallback: _fallback,
        ),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: c.ink,
      contentTextStyle: TextStyle(color: c.bg, fontSize: AppType.subheadline),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd)),
    ),
    dialogTheme: DialogThemeData(
      barrierColor: WarmPopTokens.scrim,
      backgroundColor: c.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusXl)),
      titleTextStyle: TextStyle(
          fontSize: AppType.title3,
          height: 26 / AppType.title3,
          fontWeight: FontWeight.w700,
          color: c.ink),
      contentTextStyle: TextStyle(fontSize: AppType.subheadline, height: 22 / AppType.subheadline, color: c.ink),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: c.surface,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
              top: Radius.circular(WarmPopTokens.radiusLg))),
    ),
    // Ink label, inkSoft others; `PillTabs` draws the mark.
    tabBarTheme: TabBarThemeData(
      labelColor: c.ink,
      unselectedLabelColor: c.inkSoft,
      labelStyle: const TextStyle(
          fontSize: AppType.subheadline, height: 22 / AppType.subheadline, fontWeight: FontWeight.w600),
      unselectedLabelStyle: const TextStyle(
          fontSize: AppType.subheadline, height: 22 / AppType.subheadline, fontWeight: FontWeight.w600),
      indicatorSize: TabBarIndicatorSize.tab,
      indicatorAnimation: TabIndicatorAnimation.elastic,
      dividerColor: Colors.transparent,
      dividerHeight: 0,
    ),
    dividerColor: c.line,
    // Flutter's own back and close buttons, in our drawing.
    actionIconTheme: ActionIconThemeData(
      backButtonIconBuilder: (_) => const Icon(AppIcons.back),
      closeButtonIconBuilder: (_) => const Icon(AppIcons.close),
    ),
  );
}
