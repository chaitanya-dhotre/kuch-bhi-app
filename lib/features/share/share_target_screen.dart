// C18 (12.1 D1–D12) + widget sweep W8b (D-13): the one "Send to" picker,
// for shares from other apps and for Forward. Up to 5 chats, rows with the
// last message, the picked names above Send. A share's copy into app
// storage starts only after Send.
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/tokens.dart';
import '../../core/widgets/app_button.dart';
import '../../core/widgets/app_toast.dart';
import '../../core/widgets/busy_spinner.dart';
import '../../core/widgets/chat_tile.dart';
import '../../core/widgets/empty_state.dart';
import '../../core/widgets/page_app_bar.dart';
import '../../core/widgets/search_field.dart';
import '../../core/widgets/section_header.dart';
import '../../domain/entities/conversation.dart';
import '../../domain/entities/message.dart';
import '../../infrastructure/repositories/message_repository_impl.dart';
import '../../services/share_in_service.dart';
import '../auth/providers/auth_provider.dart';
import '../chat/message_offline_policy.dart' show kUploadTooBig;
import '../chat/screens/chat_screen.dart' show canSendIn;
import '../chat/widgets/attach_sheets.dart' show showMediaQualitySheet;
import '../chat/widgets/message_body_text.dart' show ConversationPreviewText;
import '../home/providers/conversations_provider.dart';
import 'send_to.dart';
import 'share_payload.dart';

/// G1: reduced motion pushes with no animation. Pops with a [SendToResult],
/// or null when nothing was sent (the share is dropped).
Route<SendToResult> sendToRoute(
  BuildContext context, {
  List<Message>? forward,
}) {
  Widget page() => ShareTargetScreen(forward: forward);
  return MediaQuery.disableAnimationsOf(context)
      ? PageRouteBuilder<SendToResult>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (_, _, _) => page(),
        )
      : MaterialPageRoute<SendToResult>(builder: (_) => page());
}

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
    final ready = await _copyShare(share, chats.first);
    if (ready == null || !mounted) return;

    if (chats.length == 1) {
      ref.read(chatShareProvider(chats.single.id).notifier).state = ready;
      ref.read(pendingShareProvider.notifier).state = null;
      Navigator.of(context).pop(SendToResult(chats));
      return;
    }

    // Two or more chats: one quality choice, then each chat's outbox.
    final visual = ready.files.where((f) => f.kind != SharedKind.document);
    var quality = 'normal';
    if (visual.isNotEmpty) {
      setState(() => _progress = null);
      final hasPhoto = visual.any((f) => f.kind == SharedKind.photo);
      final hasVideo = visual.any((f) => f.kind == SharedKind.video);
      final picked = await showMediaQualitySheet(
        context,
        isVideo: !hasPhoto,
        mixed: hasPhoto && hasVideo,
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
        onPrepare: (i, n) {
          if (mounted) {
            setState(
              () => _progress = n == 1 ? 'Preparing…' : 'Preparing ${i + 1} of $n',
            );
          }
        },
      );
      ref.read(pendingShareProvider.notifier).state = null;
      if (mounted) Navigator.of(context).pop(result);
    } on NothingToSend {
      if (mounted) showToast(context, kShareUnreadable, error: true);
    } finally {
      await clearSharedFiles();
    }
  }

  /// Copies the share's items into app storage. Null = stopped (closed,
  /// replaced) or nothing usable; the picker stays in the second case (D8).
  Future<ReadyShare?> _copyShare(
    ShareInPayload share,
    Conversation first,
  ) async {
    final plan = planShare(share);
    final files = <({String path, SharedKind kind, String mime})>[];
    var tooBig = plan.tooBig;
    var unreadable = 0;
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
      try {
        final copied = await shareChannel.invokeMethod<String>('copyShared', {
          'uri': item.uri,
          'name': item.name,
          'maxBytes': shareMaxBytes,
        });
        if (copied == null) {
          unreadable++;
        } else {
          files.add((path: copied, kind: item.kind, mime: item.mime));
        }
      } on PlatformException catch (e) {
        e.code == 'too_big' ? tooBig++ : unreadable++;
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
        unreadable == 0 ? kUploadTooBig : kShareUnreadable,
        error: true,
      );
      return null; // the picker stays (D8)
    }
    if (tooBig > 0) {
      showToast(context, tooBigLeftOut(tooBig), error: true);
    } else if (unreadable > 0) {
      showToast(context, unreadableLeftOut(unreadable), error: true);
    }
    return ReadyShare(
      chatName: first.displayName,
      files: files,
      text: share.hasText ? share.text : null,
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
    final summaryHeight = MediaQuery.textScalerOf(context).scale(18) + 6;

    final Widget list;
    if (!convsAsync.hasValue) {
      list = const SizedBox.shrink();
    } else if (convs.isEmpty) {
      list = EmptyState(
        title: 'No chats yet',
        subtitle: _isShare
            ? 'Add a friend first, then share again.'
            : 'Add a friend first.',
        withMascot: false,
      );
    } else if (shown.isEmpty) {
      list = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Text(
          'No chats match ‘${_query.trim()}’.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 13, height: 18 / 13, color: t.inkFaint),
        ),
      );
    } else {
      list = ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          const SectionHeader('Chats'),
          for (final c in shown) _row(c),
        ],
      );
    }

    return PopScope(
      // Mid-send the messages are being written; leaving would cut it short.
      canPop: !_sending || _progress?.startsWith('Opening') == true,
      child: Scaffold(
        backgroundColor: t.bg,
        appBar: pageAppBar(
          context,
          _isShare ? 'Send to' : 'Forward to',
          leading: IconButton(
            icon: Icon(Icons.close, color: t.ink),
            tooltip: _isShare ? 'Cancel sharing' : 'Cancel forwarding',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          bottom: PreferredSize(
            preferredSize: Size.fromHeight(summaryHeight),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(72, 0, 16, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    height: 18 / 13,
                    color: t.inkSoft,
                  ),
                ),
              ),
            ),
          ),
        ),
        body: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: SearchField(
                    hint: 'Search chats',
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                Expanded(child: list),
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
                              style: TextStyle(fontSize: 15, color: t.ink),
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
              style: TextStyle(fontSize: 13, color: t.inkSoft),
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
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: blocked ? Opacity(opacity: 0.5, child: tile) : tile,
    );
  }

  /// D-13: always there, so picking never moves the list or the button.
  Widget _sendBar(BuildContext context) {
    final t = context.t;
    final n = _picked.length;
    final names = _picked.map((c) => c.displayName).join(', ');
    return DecoratedBox(
      decoration: BoxDecoration(
        color: t.surface,
        border: Border(top: BorderSide(color: t.line)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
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
                      fontSize: 14,
                      height: 20 / 14,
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
                // The count is drawn in a fixed slot so the button keeps
                // its width from 0 to 5.
                child: AppButton(
                  key: const Key('send-to-send'),
                  onPressed: n == 0 ? null : _send,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('Send'),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 14,
                        child: Text(
                          n == 0 ? '' : '$n',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
