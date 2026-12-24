import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../../core/theme/app_icons.dart';
import '../../core/theme/app_type.dart';
import '../../core/theme/tokens.dart';
import '../../core/widgets/app_field.dart';

/// Widget sweep D-14: how strong a new password looks. Advisory only: only
/// [kNeededPasswordRules] must be met; Strong is never required.
enum PasswordStrength { weak, okay, strong }

/// Round 2 B1: the list under Register's password field.
enum PasswordRule { length, lettersAndNumbers, upperAndLower, symbol, hardToGuess }

/// The author's choice (2026-12-22): these to sign up, the rest as advice.
const kNeededPasswordRules = [
  PasswordRule.length,
  PasswordRule.lettersAndNumbers,
];

const kPasswordRuleText = {
  PasswordRule.length: 'At least 8 characters',
  PasswordRule.lettersAndNumbers: 'Letters and numbers',
  PasswordRule.upperAndLower: 'Upper and lower case letters',
  PasswordRule.symbol: 'A symbol, like ! or ?',
  PasswordRule.hardToGuess: 'Not easy to guess, like a name or 1234',
};

/// PocketBase refuses a longer password.
const _maxLength = 71;
const kPasswordTooLong = 'Use $_maxLength characters or fewer';

/// The rules [password] meets. The ticks, the meter and the error all come
/// from here, so they can't disagree: every tick means Strong, and a password
/// that is allowed but Weak never has [PasswordRule.hardToGuess].
Set<PasswordRule> metPasswordRules(
  String password, {
  List<String> names = const [],
}) {
  bool has(String pattern) => RegExp(pattern, unicode: true).hasMatch(password);
  final long = password.runes.length >= 8;
  return {
    if (long) PasswordRule.length,
    if (has(r'\p{L}') && has(r'\p{Nd}')) PasswordRule.lettersAndNumbers,
    if (has(r'\p{Lu}') && has(r'\p{Ll}')) PasswordRule.upperAndLower,
    if (_symbol.hasMatch(password)) PasswordRule.symbol,
    if (long &&
        !_isCommon(password) &&
        !_hasName(password, names) &&
        !_hasRun(password.runes.toList()))
      PasswordRule.hardToGuess,
  };
}

/// What stops [password] at sign-up, or null.
String? passwordProblem(String password) {
  if (password.runes.length > _maxLength) return kPasswordTooLong;
  final met = metPasswordRules(password);
  for (final rule in kNeededPasswordRules) {
    if (!met.contains(rule)) return kPasswordRuleText[rule];
  }
  return null;
}

final _symbol = RegExp(r'[!-/:-@\[-`{-~ ]');

bool _isCommon(String password) {
  final lower = password.toLowerCase();
  final stem = lower.replaceAll(RegExp(r'[\d!@#$%^&*.?_-]+$'), '');
  return _common.contains(lower) || _common.contains(stem);
}

bool _hasName(String password, List<String> names) {
  final lower = password.toLowerCase();
  return names
      .map((n) => n.trim().toLowerCase())
      .any((n) => n.length >= 3 && lower.contains(n));
}

extension PasswordStrengthWord on PasswordStrength {
  String get word => switch (this) {
    PasswordStrength.weak => 'Weak',
    PasswordStrength.okay => 'Okay',
    PasswordStrength.strong => 'Strong',
  };
}

/// Length (8 / 12 / 16+) plus the kinds of character used (lower, upper,
/// digit, symbol, non-Latin letter such as Devanagari), minus points for a
/// name inside it or a run like `1234` / `aaaa`. A common password, or one
/// under 8, is always Weak. [names] = username and display name.
PasswordStrength passwordStrength(
  String password, {
  List<String> names = const [],
}) {
  final chars = password.runes.toList();
  if (chars.length < 8 || _isCommon(password)) return PasswordStrength.weak;
  if (metPasswordRules(password, names: names).length ==
      PasswordRule.values.length) {
    return PasswordStrength.strong;
  }

  var points = chars.length >= 16
      ? 3
      : chars.length >= 12
      ? 2
      : 1;
  var kinds = 0;
  if (RegExp('[a-z]').hasMatch(password)) kinds++;
  if (RegExp('[A-Z]').hasMatch(password)) kinds++;
  if (RegExp(r'\p{Nd}', unicode: true).hasMatch(password)) kinds++;
  if (_symbol.hasMatch(password)) kinds++;
  if (chars.any((c) => c > 0x7F)) kinds++;
  points += (kinds - 1).clamp(0, 3);
  if (_hasName(password, names)) points -= 2;
  if (_hasRun(chars)) points -= 2;

  if (points >= 4) return PasswordStrength.strong;
  if (points >= 2) return PasswordStrength.okay;
  return PasswordStrength.weak;
}

/// Four in a row going up or down by one (`1234`, `dcba`) or the same (`aaaa`).
bool _hasRun(List<int> c) {
  for (var i = 0; i + 3 < c.length; i++) {
    final d = c[i + 1] - c[i];
    if (d.abs() > 1) continue;
    if (c[i + 2] - c[i + 1] == d && c[i + 3] - c[i + 2] == d) return true;
  }
  return false;
}

/// The meter under Register's password field: 3 segments and the word, so
/// colour is never the only signal. Its room is kept while the field is
/// empty. TalkBack hears it, and what is still needed, once typing pauses.
class PasswordStrengthMeter extends StatefulWidget {
  const PasswordStrengthMeter({
    super.key,
    required this.controller,
    this.names = const [],
  });

  final TextEditingController controller;

  /// Read on each change (username, display name).
  final List<TextEditingController> names;

  @override
  State<PasswordStrengthMeter> createState() => _PasswordStrengthMeterState();
}

class _PasswordStrengthMeterState extends State<PasswordStrengthMeter> {
  Timer? _pause;
  String? _announced;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void dispose() {
    _pause?.cancel();
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  PasswordStrength get _strength => passwordStrength(
    widget.controller.text,
    names: [for (final c in widget.names) c.text],
  );

  void _changed() {
    setState(() {});
    _pause?.cancel();
    if (widget.controller.text.isEmpty) {
      _announced = null;
      return;
    }
    _pause = Timer(const Duration(milliseconds: 500), () {
      if (!mounted || widget.controller.text.isEmpty) return;
      final met = metPasswordRules(widget.controller.text);
      final needed = [
        for (final r in kNeededPasswordRules)
          if (!met.contains(r)) kPasswordRuleText[r]!.toLowerCase(),
      ];
      final said = 'Password strength: ${_strength.word.toLowerCase()}'
          '${needed.isEmpty ? '' : '. Still needed: ${needed.join(', ')}'}';
      if (said == _announced) return;
      _announced = said;
      SemanticsService.sendAnnouncement(
        View.of(context),
        said,
        Directionality.of(context),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final empty = widget.controller.text.isEmpty;
    final s = _strength;
    final filled = empty ? 0 : s.index + 1;
    final color = switch (s) {
      PasswordStrength.weak => t.error,
      PasswordStrength.okay => t.accent,
      PasswordStrength.strong => t.success,
    };
    final style = TextStyle(
      fontSize: AppType.footnote,
      height: 18 / AppType.footnote,
      fontWeight: FontWeight.w600,
      color: t.inkSoft,
    );
    return Semantics(
      label: empty ? null : 'Password strength: ${s.word.toLowerCase()}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
        child: Row(
          children: [
            for (var i = 0; i < 3; i++) ...[
              if (i > 0) const SizedBox(width: 4),
              Expanded(
                child: Container(
                  key: ValueKey('pw-seg-$i'),
                  height: 4,
                  decoration: BoxDecoration(
                    color: i < filled ? color : t.line,
                    borderRadius: BorderRadius.circular(WarmPopTokens.radiusPill),
                  ),
                ),
              ),
            ],
            const SizedBox(width: 12),
            KeepRoom(
              texts: [for (final w in PasswordStrength.values) w.word],
              style: style,
              child: Text(empty ? '' : s.word, style: style),
            ),
          ],
        ),
      ),
    );
  }
}

/// Round 2 B1: what a password needs, shown before typing and ticked live.
/// With [error] (the field was left, or submitted) the needed lines that
/// aren't met turn into the error, so nothing is said twice.
class PasswordRules extends StatelessWidget {
  const PasswordRules({
    super.key,
    required this.controller,
    this.names = const [],
    this.error = false,
  });

  final TextEditingController controller;
  final List<TextEditingController> names;
  final bool error;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([controller, ...names]),
    builder: (context, _) {
      final t = context.t;
      final password = controller.text;
      final met = metPasswordRules(
        password,
        names: [for (final c in names) c.text],
      );
      final tooLong = passwordProblem(password) == kPasswordTooLong;
      Widget heading(String text) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          text,
          style: TextStyle(
            fontSize: AppType.footnote,
            height: 18 / AppType.footnote,
            fontWeight: FontWeight.w600,
            color: t.inkSoft,
          ),
        ),
      );
      Widget line(PasswordRule rule) {
        final long = tooLong && rule == PasswordRule.length;
        return _RuleLine(
          text: long ? kPasswordTooLong : kPasswordRuleText[rule]!,
          met: met.contains(rule) && !long,
          error: error && kNeededPasswordRules.contains(rule),
        );
      }

      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            heading('Needed'),
            for (final r in kNeededPasswordRules) line(r),
            heading('Makes it stronger'),
            for (final r in PasswordRule.values)
              if (!kNeededPasswordRules.contains(r)) line(r),
          ],
        ),
      );
    },
  );
}

class _RuleLine extends StatelessWidget {
  const _RuleLine({required this.text, required this.met, required this.error});
  final String text;
  final bool met;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final bad = error && !met;
    // Three shapes, so colour is never the only signal.
    final (icon, color) = met
        ? (AppIcons.checkCircleOn, t.success)
        : bad
        ? (AppIcons.error, t.error)
        : (AppIcons.circle, t.inkSoft);
    return Semantics(
      container: true,
      excludeSemantics: true,
      liveRegion: bad,
      label: '$text, ${met ? 'done' : bad ? 'still needed' : 'not yet'}',
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Centred on the first line at any text size.
            SizedBox(
              height: MediaQuery.textScalerOf(context).scale(13) * 18 / 13,
              child: AnimatedSwitcher(
                duration: motionOf(context, WarmPopTokens.motionFast),
                child: Icon(icon, key: ValueKey(icon), size: 16, color: color),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  fontSize: AppType.footnote,
                  height: 18 / AppType.footnote,
                  color: met || bad ? t.ink : t.inkSoft,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// shortcut: a short in-code list of the most common passwords; swap for a
// bigger list only if users pick common ones the meter rates Okay.
const _common = {
  '123456',
  'password',
  '12345678',
  'qwerty',
  '123456789',
  '12345',
  '1234',
  '111111',
  '1234567',
  'dragon',
  '123123',
  'baseball',
  'abc123',
  'football',
  'monkey',
  'letmein',
  '696969',
  'shadow',
  'master',
  '666666',
  'qwertyuiop',
  '123321',
  'mustang',
  '1234567890',
  'michael',
  '654321',
  'superman',
  '1qaz2wsx',
  '7777777',
  '121212',
  '000000',
  'qazwsx',
  '123qwe',
  'killer',
  'trustno1',
  'jordan',
  'jennifer',
  'zxcvbnm',
  'asdfgh',
  'hunter',
  'buster',
  'soccer',
  'harley',
  'batman',
  'andrew',
  'tigger',
  'sunshine',
  'iloveyou',
  '2000',
  'charlie',
  'robert',
  'thomas',
  'hockey',
  'ranger',
  'daniel',
  'starwars',
  'klaster',
  '112233',
  'george',
  'computer',
  'michelle',
  'jessica',
  'pepper',
  '1111',
  'zxcvbn',
  '555555',
  '11111111',
  '131313',
  'freedom',
  '777777',
  'pass',
  'maggie',
  '159753',
  'aaaaaa',
  'ginger',
  'princess',
  'joshua',
  'cheese',
  'amanda',
  'summer',
  'love',
  'ashley',
  'nicole',
  'chelsea',
  'biteme',
  'matthew',
  'access',
  'yankees',
  '987654321',
  'dallas',
  'austin',
  'thunder',
  'taylor',
  'matrix',
  'passw0rd',
  'password1',
  'welcome',
  'admin',
  'qwerty123',
  'iloveyou1',
  'india',
  'india123',
  'asdfghjkl',
  'qwertyui',
  'whatever',
};
