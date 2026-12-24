import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/theme/app_icons.dart';
import '../../core/theme/app_type.dart';
import '../../core/theme/page_motion.dart';
import '../../core/theme/tokens.dart';
import '../../core/widgets/app_avatar.dart';
import '../../core/widgets/app_button.dart';
import '../../core/widgets/app_dialog.dart';
import '../../core/widgets/app_toast.dart';
import '../../core/widgets/floating.dart';
import '../../data/local/secure_storage/secure_storage_service.dart';
import '../../data/local/database/contact_key_store.dart';
import '../../services/app_config_service.dart' show p4RaisedProvider;
import '../../services/security_code.dart';
import '../../services/signal_providers.dart';
import '../chat/providers/chat_provider.dart' show currentUserIdProvider;
import 'key_change_providers.dart';

/// Opens the Security code screen (registry C22).
Future<void> openSecurityCode(
  BuildContext context, {
  required String userId,
  required String name,
  String? avatarUrl,
}) => Navigator.of(context).push(
  KbPageRoute<void>(
    builder: (_) =>
        SecurityCodeScreen(userId: userId, name: name, avatarUrl: avatarUrl),
  ),
);

/// Spec D3/D-10: accept a contact's new code; a verified contact gets an
/// R20 confirm first. Returns true when the code was accepted.
Future<bool> confirmAndAcceptKey(
  BuildContext context,
  WidgetRef ref, {
  required String userId,
  required String name,
}) async {
  final pin = ref.read(contactKeyProvider(userId)).asData?.value;
  if (pin != null && pin.verified) {
    final ok = await showConfirmDialog(
      context: context,
      title: 'Accept the new code?',
      body:
          "You had checked $name's old code. Only accept the new one if $name "
          'told you they reinstalled Kuch Bhi or changed phones.',
      confirmLabel: 'Accept',
    );
    if (!ok) return false;
  }
  await acceptContactKey(ref, userId);
  return true;
}

final _myLocalKeyProvider = FutureProvider.autoDispose<String?>(
  (ref) => ref.read(secureStorageProvider).getLocalPublicKey(),
);

/// Signal P4 (D-7a): the keys each side's half is computed over. sc1 (identity
/// key ‖ reset key) when this phone has an identity and the friend has one
/// (the pin when it is confirmed, else what the server shows now, so a
/// match pins it); otherwise null and the screen uses the old keys (sc0).
final _identityCodeKeysProvider = FutureProvider.autoDispose
    .family<({String mine, String theirs, bool fromServer})?, String>((
      ref,
      userId,
    ) async {
      ref.watch(contactKeyProvider(userId));
      final identity = ref.read(identityServiceProvider);
      final me = await identity.own();
      final myRk = await identity.resetPub();
      if (me == null || myRk == null) return null;
      final pin = await ref.read(contactKeyStoreProvider).get(userId);
      final mine = identityCodeKey(me.publicKey, myRk);
      if (pin != null && pin.hasIdentity && pin.idState == IdState.pinned &&
          pin.resetKey != null) {
        return (
          mine: mine,
          theirs: identityCodeKey(pin.identityKey!, pin.resetKey!),
          fromServer: false,
        );
      }
      final row = identity.bundleOf(userId);
      final ik = row?['identity_key'] as String?, rk = row?['reset_key'] as String?;
      if (ik == null || ik.isEmpty || rk == null || rk.isEmpty) return null;
      return (mine: mine, theirs: identityCodeKey(ik, rk), fromServer: true);
    });

class SecurityCodeScreen extends ConsumerWidget {
  const SecurityCodeScreen({
    super.key,
    required this.userId,
    required this.name,
    this.avatarUrl,
  });

  final String userId;
  final String name;
  final String? avatarUrl;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final pin = ref.watch(contactKeyProvider(userId)).asData?.value;
    final myId = ref.watch(currentUserIdProvider).asData?.value;
    final idKeys = ref.watch(_identityCodeKeysProvider(userId)).asData?.value;
    final v1 = idKeys != null;
    final myKey = v1 ? idKeys.mine : ref.watch(_myLocalKeyProvider).asData?.value;
    final theirKey = v1 ? idKeys.theirs : (pin?.pendingKey ?? pin?.key);
    final pending = !v1 && (pin?.isPending ?? false);
    final unconfirmed = pin?.idState == IdState.unconfirmed ||
        pin?.idState == IdState.quiet;
    final p4Raised = ref.watch(p4RaisedProvider);
    final prefix = v1 ? kSecurityCodeQrPrefixV1 : kSecurityCodeQrPrefix;

    /// Verified in person: sc1 pins the keys the code was computed from.
    Future<void> markVerified() async {
      if (v1 && idKeys.fromServer) {
        await ref.read(identityServiceProvider).verifyInPerson(userId);
      } else if (pending) {
        await acceptContactKey(ref, userId, verified: true);
      } else {
        await ref.read(contactKeyStoreProvider).setVerified(userId, true);
      }
    }

    Future<void> scan(String code) async {
      final scanned = await Navigator.of(
        context,
      ).push<String>(KbPageRoute(builder: (_) => const _ScanCodePage()));
      if (scanned == null || !context.mounted) return;
      final other = v1 ? kSecurityCodeQrPrefix : kSecurityCodeQrPrefixV1;
      if (!scanned.startsWith(prefix)) {
        // sc0 only before the P4 raise, and only for a friend who hasn't
        // switched; any other mix means one side is out of date.
        showToast(
          context,
          scanned.startsWith(other) && !p4Raised
              ? 'One of you needs to update Kuch Bhi to compare codes.'
              : "That's not a Kuch Bhi security code.",
          error: true,
        );
        return;
      }
      if (!v1 && p4Raised) {
        showToast(context, '$name needs to update Kuch Bhi first.', error: true);
        return;
      }
      if (scanned.substring(prefix.length) != code) {
        showToast(
          context,
          "These codes don't match. Don't accept until you've talked to $name.",
          error: true,
        );
        return;
      }
      await markVerified();
      if (context.mounted) {
        showToast(context, 'Codes match. $name is verified.');
      }
    }

    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Security code',
        child: SafeArea(
          top: false,
          child:
              (pin == null || theirKey == null || myId == null || myKey == null)
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      "$name's security code isn't available yet.",
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: AppType.subheadline, color: t.inkSoft),
                    ),
                  ),
                )
              : FutureBuilder<String>(
                  key: ValueKey('$myKey|$theirKey'),
                  future: v1
                      ? computeSecurityCodeV1(myId, myKey, userId, theirKey)
                      : computeSecurityCode(myId, myKey, userId, theirKey),
                  builder: (context, snap) => ListView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    children: [
                      const TopRoom(),
                      if (pending) ...[
                        _PendingNote(name: name, since: pin.pendingSince),
                        const SizedBox(height: 12),
                      ],
                      Center(
                        child: AppAvatar(
                          url: avatarUrl,
                          initials: initialsOf(name),
                          radius: 28,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'You and $name',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: AppType.body,
                          height: 22 / AppType.body,
                          fontWeight: FontWeight.w600,
                          color: t.ink,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _CodeCard(code: snap.data, prefix: prefix),
                      const SizedBox(height: 12),
                      Text(
                        "If these numbers match on $name's phone, nobody else "
                        'can read this chat. Compare them in person or on a '
                        "call, or scan $name's code.",
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: AppType.footnote,
                          height: 18 / AppType.footnote,
                          color: t.inkSoft,
                        ),
                      ),
                      if (unconfirmed) ...[
                        const SizedBox(height: 12),
                        Text(
                          "$name's code changed, and this phone couldn't "
                          'confirm it. Compare it with $name in person or on a '
                          'video call before you chat.',
                          key: const ValueKey('security-code-unconfirmed'),
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: AppType.footnote, color: t.ink),
                        ),
                      ],
                      if (!pending && !unconfirmed && pin.verified) ...[
                        const SizedBox(height: 12),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(AppIcons.checkCircleOn, color: t.success, size: 22),
                            const SizedBox(width: 8),
                            Text(
                              'Verified',
                              style: TextStyle(
                                fontSize: AppType.subheadline,
                                fontWeight: FontWeight.w600,
                                color: t.ink,
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 16),
                      AppButton(
                        key: const ValueKey('security-code-scan'),
                        expanded: true,
                        onPressed: snap.data == null
                            ? null
                            : () => unawaited(scan(snap.data!)),
                        child: Text("Scan $name's code"),
                      ),
                      const SizedBox(height: 8),
                      if (pending)
                        AppButton(
                          key: const ValueKey('security-code-accept'),
                          variant: AppButtonVariant.secondary,
                          expanded: true,
                          onPressed: () async {
                            final ok = await confirmAndAcceptKey(
                              context,
                              ref,
                              userId: userId,
                              name: name,
                            );
                            if (ok && context.mounted) Navigator.pop(context);
                          },
                          child: const Text('Accept new code'),
                        )
                      else if (pin.verified && !unconfirmed)
                        AppButton(
                          key: const ValueKey('security-code-clear'),
                          variant: AppButtonVariant.text,
                          expanded: true,
                          onPressed: () => ref
                              .read(contactKeyStoreProvider)
                              .setVerified(userId, false),
                          child: const Text('Mark as not verified'),
                        )
                      else
                        AppButton(
                          key: const ValueKey('security-code-verify'),
                          variant: AppButtonVariant.secondary,
                          expanded: true,
                          onPressed: () => unawaited(markVerified()),
                          child: const Text('Mark as verified'),
                        ),
                      if (v1) ...[
                        const SizedBox(height: 8),
                        AppButton(
                          key: const ValueKey('security-code-reset-session'),
                          variant: AppButtonVariant.text,
                          expanded: true,
                          onPressed: () => unawaited(() async {
                            final ok = await showConfirmDialog(
                              context: context,
                              title: 'Fix stuck messages?',
                              body:
                                  'Use this if messages from $name keep saying '
                                  '"Waiting for this message". Your next '
                                  'message sets up a fresh connection. Nothing '
                                  "is deleted, and $name won't see anything.",
                              confirmLabel: 'Fix',
                            );
                            if (!ok) return;
                            await ref
                                .read(sessionServiceProvider)
                                .resetSession(userId);
                            if (context.mounted) {
                              showToast(
                                context,
                                'Done. Send $name a message to finish.',
                              );
                            }
                          }()),
                          child: const Text('Fix stuck messages'),
                        ),
                      ],
                      AppButton(
                        key: const ValueKey('security-code-diagnostics'),
                        variant: AppButtonVariant.text,
                        expanded: true,
                        onPressed: () => unawaited(() async {
                          final text = await ref
                              .read(identityServiceProvider)
                              .diagnostics(userId);
                          await Clipboard.setData(ClipboardData(text: text));
                          if (context.mounted) {
                            showToast(context, 'Technical details copied.');
                          }
                        }()),
                        child: const Text('Copy technical details'),
                      ),
                    ],
                  ),
                ),
        ),
      ),
    );
  }
}

class _PendingNote extends StatelessWidget {
  const _PendingNote({required this.name, required this.since});
  final String name;
  final DateTime? since;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final when = since == null
        ? ''
        : ' on ${DateFormat('d MMM').format(since!)}';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: t.accentSoft,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.info, size: 18, color: t.accentText),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              "$name's code changed$when. These are the new numbers.",
              style: TextStyle(fontSize: AppType.footnote, height: 18 / AppType.footnote, color: t.ink),
            ),
          ),
        ],
      ),
    );
  }
}

class _CodeCard extends StatelessWidget {
  const _CodeCard({required this.code, required this.prefix});
  final String? code;
  final String prefix;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final c = code;
    final groups = c == null ? const <String>[] : securityCodeGroups(c);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
        border: Border.all(color: t.line),
      ),
      child: Column(
        children: [
          // D9: read group by group; wraps by whole groups at large text.
          Semantics(
            label: c == null ? 'Working out the code' : groups.join(', '),
            child: ExcludeSemantics(
              child: LayoutBuilder(
                builder: (context, box) {
                  final style = TextStyle(
                    fontSize: AppType.subheadline,
                    height: 22 / AppType.subheadline,
                    color: t.ink,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  );
                  final cells = c == null ? List.filled(12, '·····') : groups;
                  // D1: 3 rows of 4 (a wide phone wrapped 7 + 5); fewer per
                  // row only when 4 whole groups don't fit (large text).
                  final groupWidth = (TextPainter(
                    text: TextSpan(text: '00000', style: style),
                    textDirection: Directionality.of(context),
                    textScaler: MediaQuery.textScalerOf(context),
                  )..layout()).width;
                  final perRow = [4, 3, 2, 1].firstWhere(
                    (n) => n * groupWidth + (n - 1) * 12 <= box.maxWidth,
                    orElse: () => 1,
                  );
                  return Column(
                    key: const ValueKey('security-code-digits'),
                    children: [
                      for (var i = 0; i < cells.length; i += perRow)
                        Padding(
                          padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              for (
                                var j = i;
                                j < i + perRow && j < cells.length;
                                j++
                              ) ...[
                                if (j > i) const SizedBox(width: 12),
                                Text(cells[j], style: style),
                              ],
                            ],
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
          if (c != null) ...[
            const SizedBox(height: 12),
            // A white tile in both themes so it scans (spec D2), as Profile's.
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: WarmPopTokens.surface,
                borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
              ),
              child: ExcludeSemantics(
                child: QrImageView(
                  data: '$prefix$c',
                  version: QrVersions.auto,
                  size: 176,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: WarmPopTokens.ink,
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.square,
                    color: WarmPopTokens.ink,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Full-screen scanner (spec D4). Pops with the raw QR text.
class _ScanCodePage extends StatefulWidget {
  const _ScanCodePage();

  @override
  State<_ScanCodePage> createState() => _ScanCodePageState();
}

class _ScanCodePageState extends State<_ScanCodePage> {
  var _done = false;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Scan their code',
        child: SafeArea(
          minimum: const EdgeInsets.all(16),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(WarmPopTokens.radiusMd),
            child: MobileScanner(
              errorBuilder: (context, error, child) {
                if (!_done) {
                  _done = true;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!context.mounted) return;
                    showToast(context, "Couldn't open the camera.", error: true);
                    Navigator.of(context).pop();
                  });
                }
                return ColoredBox(color: t.surface2);
              },
              onDetect: (capture) {
                final raw = capture.barcodes.firstOrNull?.rawValue;
                if (_done || raw == null) return;
                _done = true;
                Navigator.of(context).pop(raw);
              },
            ),
          ),
        ),
      ),
    );
  }
}
