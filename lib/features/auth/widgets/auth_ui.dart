import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../chat/message_offline_policy.dart';

/// A4: the auth screens' side gutter.
const kAuthGutter = 24.0;

/// A3 / I1: h1 24/30 w700 ink, announced as a heading.
class AuthTitle extends StatelessWidget {
  const AuthTitle(this.text, {super.key, this.align = TextAlign.center});
  final String text;
  final TextAlign align;

  @override
  Widget build(BuildContext context) => Semantics(
        header: true,
        child: Text(
          text,
          textAlign: align,
          style: TextStyle(
            fontSize: AppType.title1,
            height: 34 / AppType.title1,
            fontWeight: FontWeight.w700,
            color: context.t.ink,
          ),
        ),
      );
}

/// A3: body 15/22 inkSoft.
TextStyle authBodyStyle(BuildContext context) =>
    TextStyle(fontSize: AppType.subheadline, height: 22 / AppType.subheadline, color: context.t.inkSoft);

/// G5: a network action offline gets exactly one 38% dim (the caller also
/// disables it).
class OfflineDim extends StatelessWidget {
  const OfflineDim({super.key, required this.online, required this.child});
  final bool online;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      Opacity(opacity: online ? 1 : .38, child: child);
}

/// G5: the screen's single offline hint, centred under the primary button.
class OfflineActionHint extends StatelessWidget {
  const OfflineActionHint({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          kOfflineActionHint,
          textAlign: TextAlign.center,
          style: TextStyle(
              fontSize: AppType.footnote, height: 18 / AppType.footnote, color: context.t.inkSoft),
        ),
      );
}

/// C2 / D5: prompt + R3 text link, wrapping at large text sizes.
class AuthFooter extends StatelessWidget {
  const AuthFooter({
    super.key,
    required this.prompt,
    required this.action,
    required this.onPressed,
  });
  final String prompt;
  final String action;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(prompt, style: authBodyStyle(context)),
          AppButton(
            variant: AppButtonVariant.text,
            onPressed: onPressed,
            child: Text(action),
          ),
        ],
      );
}

/// C5: the show-password toggle.
class PasswordToggle extends StatelessWidget {
  const PasswordToggle({
    super.key,
    required this.obscured,
    required this.onPressed,
    this.noun = 'password',
  });
  final bool obscured;
  final VoidCallback onPressed;
  final String noun;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: obscured ? 'Show $noun' : 'Hide $noun',
        icon: Icon(
          obscured ? AppIcons.show : AppIcons.hide,
          color: context.t.inkSoft,
        ),
        onPressed: onPressed,
      );
}

/// Account deletion A7 (D-11): age and policy, one line, no checkbox.
class SignUpConsentLine extends StatelessWidget {
  const SignUpConsentLine({super.key});

  static const lead = "By signing up you confirm you're 18 or older and "
      'agree to the ';

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final style = TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.inkSoft);
    return Text.rich(
      TextSpan(style: style, children: [
        const TextSpan(text: lead),
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: Semantics(
            link: true,
            child: GestureDetector(
              key: const ValueKey('privacy-policy-link'),
              behavior: HitTestBehavior.opaque,
              onTap: () => launchUrl(
                Uri.parse(AppConstants.privacyPolicyUrl),
                mode: LaunchMode.externalApplication,
              ),
              child: Text('Privacy policy',
                  style: style.copyWith(
                      color: t.ink,
                      fontWeight: FontWeight.w600,
                      decoration: TextDecoration.underline)),
            ),
          ),
        ),
        const TextSpan(text: '.'),
      ]),
      textAlign: TextAlign.center,
    );
  }
}
