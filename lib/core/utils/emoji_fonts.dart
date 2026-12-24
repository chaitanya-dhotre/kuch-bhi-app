import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

/// The phone's own emoji wherever it has them, ours only for what it lacks
/// (round 2, C19). Flutter can't use Android's emoji updates, so an older
/// phone shows an empty box for a newer emoji. Noto Color Emoji is cut into
/// one font per emoji version (tool/emoji_font/build.py) and only the ones
/// this phone needs are loaded, after the first frame.

/// Each emoji version with samples: new characters, or older ones newly
/// joined, whichever the version added.
const _samples = <String, List<String>>{
  '13_1': ['❤️‍🔥', '😶‍🌫️'],
  '14_0': ['🫥', '🫰'],
  '15_0': ['🫨', '🩷'],
  '15_1': ['🐦‍🔥', '🍋‍🟩'],
  '16_0': ['🫩', '🪾'],
  '17_0': ['\u{1FAEA}', '\u{1FAC8}'],
};

/// Listed behind the phone's font; a name that was never loaded is skipped.
final emojiFontFamilies = [for (final v in _samples.keys) 'NotoEmoji$v'];

/// The versions with a sample the phone can't draw. An emoji it has is as
/// wide as any other; a box, or a joined one falling apart, is not. Asked of
/// the text engine itself, because Android counts updates Flutter can't use.
List<String> missingEmojiVersions(double Function(String text) widthOf) {
  final emoji = widthOf('😀');
  return [
    for (final MapEntry(key: version, value: samples) in _samples.entries)
      if (samples.any((s) => (widthOf(s) - emoji).abs() > emoji * .02)) version,
  ];
}

/// The width in the phone's own fonts alone.
double _systemWidth(String text) {
  final builder = ui.ParagraphBuilder(ui.ParagraphStyle(fontSize: 40))
    ..addText(text);
  final paragraph = builder.build()
    ..layout(const ui.ParagraphConstraints(width: double.infinity));
  final width = paragraph.maxIntrinsicWidth;
  paragraph.dispose();
  return width;
}

/// Loads the missing ones. Text on screen is drawn again by itself.
Future<List<String>> loadMissingEmojiFonts() async {
  final missing = missingEmojiVersions(_systemWidth);
  for (final version in missing) {
    final name = 'NotoEmoji$version';
    await (FontLoader(name)
          ..addFont(rootBundle.load('assets/fonts/NotoEmoji/$name.ttf')))
        .load();
  }
  return missing;
}
