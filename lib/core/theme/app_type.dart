/// The app's text sizes: Apple's text styles, by their names (round 2, C25).
/// One job per size, the same on every screen. Weights: titles 700, names,
/// rows and buttons 600, the rest 400.
///
/// Emoji drawn as pictures and letters inside an avatar are not text sizes;
/// they keep their own numbers (gate: test/core/type_scale_test.dart).
abstract final class AppType {
  /// The title of a page of its own (sign-in, lock, set-up, Home), and codes
  /// or times shown big.
  static const double title1 = 28;

  /// App bars, sheets, dialogs, a group's name.
  static const double title3 = 20;

  /// Names, message text, row titles, buttons, and whatever you type.
  static const double body = 17;

  /// The line under a name, and text that explains.
  static const double subheadline = 15;

  /// Help under a setting, times in a list, chips, banners.
  static const double footnote = 13;

  /// Small notes inside the chat.
  static const double caption1 = 12;

  /// Times under a message, badges, section headers.
  static const double caption2 = 11;
}
