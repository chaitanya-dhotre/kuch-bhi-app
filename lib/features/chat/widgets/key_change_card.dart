import 'package:flutter/material.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_button.dart';
import '../../../data/local/database/contact_key_store.dart';

/// Registry C21 (key-change-warning spec D5): takes the DM composer's place
/// while the contact's new security code is not accepted. No solid primary:
/// accepting must not look like the default.
class KeyChangeCard extends StatelessWidget {
  const KeyChangeCard({
    super.key,
    required this.name,
    required this.onCompare,
    required this.onAccept,
  });

  final String name;
  final VoidCallback onCompare;
  final VoidCallback onAccept;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final compare = AppButton(
      key: const ValueKey('key-change-compare'),
      variant: AppButtonVariant.tonal,
      expanded: true,
      onPressed: onCompare,
      child: const Text('Compare codes'),
    );
    final accept = AppButton(
      key: const ValueKey('key-change-accept'),
      variant: AppButtonVariant.secondary,
      expanded: true,
      onPressed: onAccept,
      child: const Text('Accept'),
    );
    // D9: at large text the buttons stack instead of squeezing.
    final big = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    return SafeArea(
      top: false,
      child: Container(
        key: const ValueKey('key-change-card'),
        margin: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
          border: Border.all(color: t.line),
        ),
        // D9: at 200 % on a small phone the copy is taller than half the
        // screen; it scrolls inside the card so the chat keeps its room.
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.5,
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      AppIcons.shield,
                      size: 20,
                      color: t.accentText,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Semantics(
                          header: true,
                          child: Text(
                            "$name's security code changed",
                            style: TextStyle(
                              fontSize: AppType.body,
                              height: 22 / AppType.body,
                              fontWeight: FontWeight.w600,
                              color: t.ink,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'This usually means $name reinstalled Kuch Bhi or '
                          'changed phones. It can also mean someone else is '
                          'trying to read this chat. Compare codes with $name '
                          'before you send anything.',
                          style: TextStyle(
                            fontSize: AppType.footnote,
                            height: 18 / AppType.footnote,
                            color: t.inkSoft,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (big) ...[
                compare,
                const SizedBox(height: 8),
                accept,
              ] else
                Row(
                  children: [
                    Expanded(child: compare),
                    const SizedBox(width: 8),
                    Expanded(child: accept),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Signal P4 (§8): why a DM composer can't send, or null. A forced change
/// waits for an in-person check; after the P4 raise a friend with no
/// identity key, or whose last publish couldn't be confirmed, gets no
/// scheme-1 fallback.
String? blockedComposerText({
  required ContactKey? pin,
  required bool p4Raised,
  required String name,
}) {
  // Checking the code settles both states (identityService.verifyInPerson).
  final check = "Check $name's security code to send messages";
  if (pin?.idState == IdState.unconfirmed) return check;
  if (!p4Raised) return null;
  if (pin == null || !pin.hasIdentity) {
    return 'You can send messages once $name updates Kuch Bhi';
  }
  return pin.idState == IdState.quiet ? check : null;
}

/// Takes the composer's place while [blockedComposerText] says so. A tap
/// opens the security code screen.
class BlockedComposer extends StatelessWidget {
  const BlockedComposer({super.key, required this.text, required this.onTap});

  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return SafeArea(
      top: false,
      child: Semantics(
        button: true,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          // C18: the ripple is the card itself, not the margin around it.
          child: Material(
            color: t.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
              side: BorderSide(color: t.line),
            ),
            child: InkWell(
              key: const ValueKey('blocked-composer'),
              onTap: onTap,
              borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 17,
                  vertical: 15,
                ),
                child: Row(
                  children: [
                    Icon(AppIcons.shield, size: 20, color: t.accentText),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        text,
                        style: TextStyle(
                          fontSize: AppType.subheadline,
                          height: 20 / AppType.subheadline,
                          color: t.ink,
                        ),
                      ),
                    ),
                    Icon(AppIcons.chevronRight, size: 20, color: t.inkSoft),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
