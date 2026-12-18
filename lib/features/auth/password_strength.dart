import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';

import '../../core/theme/tokens.dart';

/// Widget sweep D-14: how strong a new password looks. Advisory only: the
/// rule to submit stays "8 or more"; Strong is never required.
enum PasswordStrength { weak, okay, strong }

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
  if (chars.length < 8) return PasswordStrength.weak;
  final lower = password.toLowerCase();
  final stem = lower.replaceAll(RegExp(r'[\d!@#$%^&*.?_-]+$'), '');
  if (_common.contains(lower) || _common.contains(stem)) {
    return PasswordStrength.weak;
  }

  var points = chars.length >= 16
      ? 3
      : chars.length >= 12
      ? 2
      : 1;
  var kinds = 0;
  if (RegExp('[a-z]').hasMatch(password)) kinds++;
  if (RegExp('[A-Z]').hasMatch(password)) kinds++;
  if (RegExp(r'\d').hasMatch(password)) kinds++;
  if (RegExp(r'[!-/:-@\[-`{-~ ]').hasMatch(password)) kinds++;
  if (chars.any((c) => c > 0x7F)) kinds++;
  points += (kinds - 1).clamp(0, 3);

  for (final n in names) {
    final name = n.trim().toLowerCase();
    if (name.length >= 3 && lower.contains(name)) {
      points -= 2;
      break;
    }
  }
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
/// colour is never the only signal. TalkBack hears it once typing pauses.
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
  PasswordStrength? _announced;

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
      final s = _strength;
      if (s == _announced) return;
      _announced = s;
      SemanticsService.sendAnnouncement(
        View.of(context),
        'Password strength: ${s.word.toLowerCase()}',
        Directionality.of(context),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.controller.text.isEmpty) return const SizedBox.shrink();
    final t = context.t;
    final s = _strength;
    final filled = s.index + 1;
    final color = switch (s) {
      PasswordStrength.weak => t.error,
      PasswordStrength.okay => t.accent,
      PasswordStrength.strong => t.success,
    };
    return Semantics(
      label: 'Password strength: ${s.word.toLowerCase()}',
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
            Text(
              s.word,
              style: TextStyle(
                fontSize: 13,
                height: 18 / 13,
                fontWeight: FontWeight.w600,
                color: t.inkSoft,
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
