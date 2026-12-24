// C18 (12.1 D1–D12) + widget sweep W8b (D-13): the one "Send to" picker,
// for shares from other apps and for Forward. Up to 5 chats, rows with the
// last message, the picked names above Send. A share's copy into app
// storage starts only after Send.
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/app_strings.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_type.dart';
import '../../core/theme/page_motion.dart';
import '../../core/theme/tokens.dart';
import '../../core/widgets/app_button.dart';
import '../../core/widgets/app_toast.dart';
import '../../core/widgets/busy_spinner.dart';
import '../../core/widgets/chat_tile.dart';
import '../../core/widgets/empty_state.dart';
import '../../core/widgets/hit_pad.dart';
import '../../core/widgets/floating.dart';
import '../../core/widgets/search_field.dart';
import '../../core/widgets/section_header.dart';
import '../../domain/entities/conversation.dart';
import '../../domain/entities/message.dart';
import '../../infrastructure/media/media_preparer.dart'
    show freeStorageBytes, kSpareBytes;
import '../../infrastructure/repositories/message_repository_impl.dart';
import '../../services/media_upload_service.dart';
import '../../services/share_in_service.dart';
import '../auth/providers/auth_provider.dart';
import '../chat/message_offline_policy.dart' show kUploadTooBig;
import '../chat/screens/chat_screen.dart' show canSendIn;
import '../chat/widgets/attach_sheets.dart'
    show pickedNotSent, showMediaQualitySheet;
import '../chat/widgets/message_body_text.dart' show ConversationPreviewText;
import '../home/providers/conversations_provider.dart';
import '../mascot/capy.dart';
import 'send_to.dart';
import 'share_payload.dart';

/// Pops with a [SendToResult], or null when nothing was sent (the share is
/// dropped).
Route<SendToResult> sendToRoute(
  BuildContext context, {
  List<Message>? forward,
}) => KbPageRoute(builder: (_) => ShareTargetScreen(forward: forward));

/// The share-in picker (12.1).
Route<SendToResult> shareTargetRoute(BuildContext context) =>
    sendToRoute(context);

/// D-6: Forward [messages] through the picker; shows the result's toast.
/// True when something was sent.
Future<bool> forwardWithPicker(
  BuildContext context,
  List<Message> messages,
) async {
  final result = await Navigator.of(
    context,
    rootNavigator: true,
  ).push(sendToRoute(context, forward: messages));
  if (result == null || !context.mounted) return false;
  showToast(context, result.toast!, error: result.error);
  return true;
}

const kCantSendHere = "You can't send messages in this chat.";

class ShareTargetScreen extends ConsumerStatefulWidget {
  const ShareTargetScreen({super.key, this.forward});

  /// Null = a share from another app (12.1); else the messages to forward.
  final List<Message>? forward;

  @override
  ConsumerState<ShareTargetScreen> createState() => _ShareTargetScreenState();
}

class _ShareTargetScreenState extends ConsumerState<ShareTargetScreen> {
  String _query = '';

  /// Picked chats, in the order tapped.
  final _picked = <Conversation>[];

  /// Chats found unable to send: greyed with the reason.
  final _blocked = <String>{};

  /// One send check at a time per chat.
  final _checking = <String>{};

  /// Scrim text; null = no scrim.
  String? _progress;

  /// One Send at a time, from the first copy to the pop.
  bool _sending = false;

  bool get _isShare => widget.forward == null;

  @override
  void initState() {
    super.initState();
    if (_isShare) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _arrived(ref.read(pendingShareProvider));
      });
    }
  }

  // C2 toast for the share on screen; a newer share with nothing usable
  // closes the picker (B6, B7).
  void _arrived(ShareInPayload? share) {
    if (share == null) return;
    final plan = planShare(share);
    if (plan.isEmpty) {
      showToast(
        context,
        plan.tooBig > 0 ? kUploadTooBig : kShareUnreadable,
        error: true,
      );
      Navigator.of(context).pop();
    } else if (plan.overCap) {
      showToast(context, 'Only the first 20 were added.');
    }
  }

  Future<bool> _canSend(Conversation conv) async {
    if (!conv.isGroup) return true;
    final repo = ref.read(messageRepositoryProvider);
    final auth = ref.read(authProvider).valueOrNull;
    final myId = auth is AuthAuthenticated ? auth.user.id : '';
    try {
      const wait = Duration(seconds: 3);
      final members = await repo.watchGroupMembers(conv.id).first.timeout(wait);
      final keyReady = await repo.hasUsableKey(conv.id).timeout(wait);
      final me = members.where((m) => m.id == myId).firstOrNull;
      return canSendIn(conv, myRole: me?.groupRole, keyReady: keyReady);
    } catch (e) {
      debugPrint('[Share] send check failed: $e');
      return true; // the send checks again (E1)
    }
  }

  void _announce(String text) => SemanticsService.sendAnnouncement(
    View.of(context),
    text,
    Directionality.of(context),
  );

  Future<void> _toggle(Conversation conv) async {
    if (_sending || _checking.contains(conv.id)) return;
    final at = _picked.indexWhere((c) => c.id == conv.id);
    if (at >= 0) {
      setState(() => _picked.removeAt(at));
      _announce('Not selected, ${_picked.length} of $kMaxSendTargets');
      return;
    }
    if (_picked.length >= kMaxSendTargets) {
      showToast(context, 'You can send to $kMaxSendTargets chats at once.');
      return;
    }
    if (_blocked.contains(conv.id)) {
      showToast(context, kCantSendHere, error: true);
      return;
    }
    _checking.add(conv.id);
    final ok = await _canSend(conv);
    _checking.remove(conv.id);
    if (!mounted) return;
    if (!ok) {
      setState(() => _blocked.add(conv.id));
      showToast(context, kCantSendHere, error: true);
      return;
    }
    if (_picked.length >= kMaxSendTargets) return;
    setState(() => _picked.add(conv));
    _announce('Selected, ${_picked.length} of $kMaxSendTargets');
  }

  Future<void> _send() async {
    if (_sending || _picked.isEmpty) return;
    _sending = true;
    try {
      _isShare ? await _sendShare() : await _sendForward();
    } finally {
      _sending = false;
      if (mounted && _progress != null) setState(() => _progress = null);
    }
  }

  Future<void> _sendForward() async {
    setState(() => _progress = 'Sending…');
    try {
      final result = await forwardMessages(
        ref,
        widget.forward!,
        List.of(_picked),
      );
      if (mounted) Navigator.of(context).pop(result);
    } on NothingToSend {
      if (!mounted) return;
      showToast(
        context,
        "Couldn't load what you picked. Try again when you're online.",
        error: true,
      );
    }
  }

  Future<void> _sendShare() async {
    final share = ref.read(pendingShareProvider);
    if (share == null) return;
    final chats = List.of(_picked);
    final copied = await _copyShare(share, chats.first);
    if (copied == null || !mounted) return;
    final (ready, leftOut) = copied;
    final visual = [
      for (final f in ready.files)
        if (f.kind != SharedKind.document) f,
    ];
    // Behind the quality sheet nobody would see the toast: the sheet says it.
    final asksQuality = chats.length > 1 && visual.isNotEmpty;
    if (leftOut != null && !asksQuality) {
      showToast(context, leftOut, error: true);
    }

    if (chats.length == 1) {
      ref.read(chatShareProvider(chats.single.id).notifier).state = ready;
      ref.read(pendingShareProvider.notifier).state = null;
      Navigator.of(context).pop(SendToResult(chats));
      return;
    }

    // Two or more chats: one quality choice, then each chat's outbox.
    var quality = 'normal';
    if (asksQuality) {
      final hasPhoto = visual.any((f) => f.kind == SharedKind.photo);
      final hasVideo = visual.any((f) => f.kind == SharedKind.video);
      final longest = await _longestVideo(visual);
      if (!mounted) return;
      setState(() => _progress = null);
      final picked = await showMediaQualitySheet(
        context,
        isVideo: !hasPhoto,
        mixed: hasPhoto && hasVideo,
        longest: longest,
        several: visual.length > 1,
        note: leftOut,
      );
      if (picked == null || !mounted) {
        await clearSharedFiles();
        return;
      }
      quality = picked;
    }
    setState(() => _progress = 'Sending…');
    try {
      final result = await sendShareToChats(
        ref,
        ready,
        chats,
        quality: quality,
      );
      ref.read(pendingShareProvider.notifier).state = null;
      if (mounted) Navigator.of(context).pop(result);
    } on NothingToSend {
      if (mounted) showToast(context, kShareUnreadable, error: true);
    } catch (e) {
      debugPrint('[Share] not sent: ${e.runtimeType}');
      final only = visual.length == 1 ? visual.single.kind : null;
      if (mounted) {
        showToast(
          context,
          pickedNotSent(e, switch (only) {
            SharedKind.video => 'video',
            SharedKind.photo => 'photo',
            _ => null,
          }),
          error: true,
        );
      }
    } finally {
      await clearSharedFiles();
    }
  }

  /// Seconds of the longest video in [files]; 0 when none can be read.
  Future<int> _longestVideo(
    List<({String path, SharedKind kind, String mime})> files,
  ) async {
    var longest = 0;
    for (final f in files) {
      if (f.kind != SharedKind.video) continue;
      try {
        final info = await ref
            .read(mediaUploadServiceProvider)
            .videoInfo(File(f.path));
        longest = math.max(longest, info.seconds);
      } catch (e) {
        debugPrint('[Share] video not read: ${e.runtimeType}');
      }
    }
    return longest;
  }

  /// Copies the share's items into app storage; the text says what was left
  /// out. Null = stopped (closed, replaced) or nothing usable; the picker
  /// stays in the second case (D8).
  Future<(ReadyShare, String?)?> _copyShare(
    ShareInPayload share,
    Conversation first,
  ) async {
    final plan = planShare(share);
    final files = <({String path, SharedKind kind, String mime})>[];
    var tooBig = plan.tooBig;
    var unreadable = 0;
    var missing = 0; // bytes this phone is short of, for a video's copy
    for (var i = 0; i < plan.items.length; i++) {
      // Closed (back / ✕): the service deletes the copies. Replaced (B6): we do.
      if (!mounted) return null;
      if (!identical(ref.read(pendingShareProvider), share)) {
        setState(() => _progress = null);
        await clearSharedFiles();
        return null;
      }
      setState(
        () => _progress = plan.items.length == 1
            ? 'Opening…'
            : 'Opening ${i + 1} of ${plan.items.length}',
      );
      final item = plan.items[i];
      var maxBytes = shareMaxBytes;
      final video = item.kind == SharedKind.video;
      if (video) {
        // It gets smaller later, so only this phone's space is a limit.
        final free = await freeStorageBytes();
        maxBytes = free == null ? 1 << 40 : math.max(0, free - kSpareBytes);
        if (item.size > maxBytes) {
          missing = math.max(missing, item.size - maxBytes);
          continue;
        }
      }
      try {
        final copied = await shareChannel.invokeMethod<String>('copyShared', {
          'uri': item.uri,
          'name': item.name,
          'maxBytes': maxBytes,
        });
        if (copied == null) {
          unreadable++;
        } else {
          files.add((path: copied, kind: item.kind, mime: item.mime));
        }
      } on PlatformException catch (e) {
        if (e.code != 'too_big') {
          unreadable++;
        } else if (video) {
          missing = math.max(missing, shareMaxBytes); // its size wasn't given
        } else {
          tooBig++;
        }
      } catch (e) {
        debugPrint('[Share] copy failed: $e');
        unreadable++;
      }
    }
    if (!mounted) return null;
    if (!identical(ref.read(pendingShareProvider), share)) {
      setState(() => _progress = null);
      await clearSharedFiles();
      return null;
    }

    if (files.isEmpty && !share.hasText) {
      setState(() => _progress = null);
      await clearSharedFiles();
      if (!mounted) return null;
      showToast(
        context,
        missing > 0
            ? noSpaceText(missing)
            : unreadable == 0
            ? kUploadTooBig
            : kShareUnreadable,
        error: true,
      );
      return null; // the picker stays (D8)
    }
    return (
      ReadyShare(
        chatName: first.displayName,
        files: files,
        text: share.hasText ? share.text : null,
      ),
      missing > 0
          ? noSpaceText(missing)
          : tooBig > 0
          ? tooBigLeftOut(tooBig)
          : unreadable > 0
          ? unreadableLeftOut(unreadable)
          : null,
    );
  }

  String _forwardSummary(List<Message> rows) {
    final n = rows.where(forwardable).length;
    if (n == 1) {
      return switch (rows.firstWhere(forwardable).type) {
        'image' => '1 photo',
        'video' => '1 video',
        'voice' => '1 voice message',
        'document' => '1 document',
        'sticker' => '1 sticker',
        _ => '1 message',
      };
    }
    return '$n messages';
  }

  @override
  Widget build(BuildContext context) {
    if (_isShare) ref.listen(pendingShareProvider, (_, next) => _arrived(next));
    final t = context.t;
    final String summary;
    if (_isShare) {
      final share = ref.watch(pendingShareProvider);
      final plan = share == null ? null : planShare(share);
      summary = plan == null ? '' : shareSummary(plan.items, plan.text);
    } else {
      summary = _forwardSummary(widget.forward!);
    }
    final convsAsync = ref.watch(conversationsProvider);
    // Same rows as home's Chats section: unsynced direct chats are left out.
    final convs = (convsAsync.valueOrNull ?? const <Conversation>[])
        .where((c) => !(c.type == 'direct' && c.otherUser == null))
        .toList();
    final query = _query.trim().toLowerCase();
    final shown = query.isEmpty
        ? convs
        : convs
              .where((c) => c.displayName.toLowerCase().contains(query))
              .toList();

    final Widget list;
    if (!convsAsync.hasValue) {
      list = const SizedBox.shrink();
    } else if (convs.isEmpty) {
      list = EmptyState(
        title: 'No chats yet',
        subtitle: _isShare
            ? 'Add a friend first, then share again.'
            : 'Add a friend first.',
      );
    } else if (shown.isEmpty) {
      list = EmptyState(
        act: CapyAct.rest,
        title: 'Nothing found',
        subtitle: 'No chats match “${_query.trim()}”.',
      );
    } else {
      list = ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          const TopRoom(),
          const SectionHeader('Chats', top: 16, start: 28),
          for (final c in shown) _row(c),
        ],
      );
    }

    return PopScope(
      // Mid-send the messages are being written; leaving would cut it short.
      canPop: !_sending || _progress?.startsWith('Opening') == true,
      child: Scaffold(
        backgroundColor: t.bg,
        body: FloatingPage(
          title: _isShare ? 'Send to' : 'Forward to',
          leading: FloatingButton(
            icon: AppIcons.close,
            tooltip: _isShare ? 'Cancel sharing' : 'Cancel forwarding',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          subtitle: summary,
          // Out of the way, in its place, while the messages are on their way.
          below: Visibility(
            visible: _progress == null,
            maintainState: true,
            maintainAnimation: true,
            maintainSize: true,
            child: Padding(
              // On the cards' own edge.
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: SearchField(
                hint: 'Search chats',
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          ),
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: Stack(children: [list, const BottomFade()])),
                  _sendBar(context),
                ],
              ),
              if (_progress != null)
                Positioned.fill(
                  child: ColoredBox(
                    color: t.bg.withValues(alpha: 0.92),
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const BusySpinner(),
                            const SizedBox(height: 12),
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                _progress!,
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: AppType.subheadline, color: t.ink),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(Conversation c) {
    final t = context.t;
    final blocked = _blocked.contains(c.id);
    final selected = _picked.any((p) => p.id == c.id);
    const fallback = 'No messages yet';
    final tile = ChatTile(
      key: ValueKey('share-target-${c.id}'),
      title: c.displayName,
      subtitle: blocked ? kCantSendHere : fallback,
      subtitleWidget: blocked
          ? null
          : ConversationPreviewText(
              conversation: c,
              fallback: fallback,
              style: TextStyle(fontSize: AppType.subheadline, color: t.inkSoft),
            ),
      semanticSubtitle: blocked ? kCantSendHere : null,
      time: c.lastMessageAt == null ? null : chatTileTime(c.lastMessageAt!),
      avatarUrl: c.isGroup ? c.iconUrl : c.avatarUrl,
      isGroup: c.isGroup,
      isPinned: c.isPinned,
      selected: selected,
      onTap: () => _toggle(c),
    );
    return Padding(
      // Home's row: same edges, same gap, and no dead gap between two.
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: HitPad(
        vertical: 8,
        child: blocked ? Opacity(opacity: 0.5, child: tile) : tile,
      ),
    );
  }

  /// D-13: always there, so picking never moves the list or the button.
  Widget _sendBar(BuildContext context) {
    final t = context.t;
    final n = _picked.length;
    final names = _picked.map((c) => c.displayName).join(', ');
    // The message field's shape, in its place.
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
        child: FloatingSurface(
          radius: WarmPopTokens.radiusXl + 8,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      n == 0 ? 'Pick up to $kMaxSendTargets chats' : names,
                      key: const Key('send-to-names'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppType.subheadline,
                        height: 20 / AppType.subheadline,
                        color: n == 0 ? t.inkSoft : t.ink,
                        fontWeight: n == 0 ? FontWeight.w400 : FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Semantics(
                  button: true,
                  enabled: n > 0,
                  label: n == 0
                      ? 'Send'
                      : 'Send to $n ${n == 1 ? 'chat' : 'chats'}',
                  excludeSemantics: true,
                  onTap: n == 0 ? null : _send,
                  // As wide as "Send 5" from the start, so it never changes size.
                  child: AppButton(
                    key: const Key('send-to-send'),
                    onPressed: n == 0 ? null : _send,
                    // The bar's 32 less the 8 around it.
                    radius: WarmPopTokens.radiusXl,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        const Visibility.maintain(
                          visible: false,
                          child: Text('Send $kMaxSendTargets'),
                        ),
                        // In the middle as a whole; the word glides over when
                        // the number comes or goes.
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('Send'),
                            AnimatedSize(
                              duration: motionOf(
                                context,
                                WarmPopTokens.motionFast,
                              ),
                              curve: WarmPopTokens.curveEnter,
                              child: Text(n == 0 ? '' : ' $n'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
