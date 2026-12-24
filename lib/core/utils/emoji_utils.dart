import 'package:characters/characters.dart';

/// Returns true when the entire string is emoji characters —
/// no letters, digits, or punctuation. Used to render emoji-only
/// messages larger without a bubble background.
bool isEmojiOnly(String text) {
  final t = text.trim();
  final glyphCount = t.characters.length;
  if (glyphCount < 1 || glyphCount > 3) return false;
  return !RegExp(
    r'''[a-zA-Z0-9\s!@#\$%^&*()\-_=+\[\]{};:'",.<>/?\\|`~]''',
  ).hasMatch(t);
}

/// Extract the first URL from a string.
RegExp _urlRe = RegExp(r'https?://[^\s]+', caseSensitive: false);

String? extractFirstUrl(String text) => _urlRe.firstMatch(text)?.group(0);

/// C20: [body] (or its [start]–[end] slice) as it is drawn: a zero-width
/// space between a link's letters, so a long link fills each line instead of
/// leaving a gap. For drawing only; copy and open use the body itself.
String drawnText(String body, [int start = 0, int? end]) {
  final to = end ?? body.length;
  final out = StringBuffer();
  var at = start;
  for (final link in _urlRe.allMatches(body)) {
    final a = link.start < start ? start : link.start;
    final b = link.end > to ? to : link.end;
    if (a >= b) continue;
    out
      ..write(body.substring(at, a))
      ..write(body.substring(a, b).characters.join('\u200B'));
    at = b;
  }
  out.write(body.substring(at, to));
  return out.toString();
}
