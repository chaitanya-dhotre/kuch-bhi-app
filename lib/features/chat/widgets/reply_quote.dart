import 'package:flutter/material.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../voice_body.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/decrypt/body_cache.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/local/database/app_database.dart';
import '../../../domain/entities/message.dart';
import '../providers/chat_provider.dart';
import '../providers/album_provider.dart';
import '../chat_run_grouping.dart' show albumLabel;
import '../../../core/theme/tokens.dart';
import 'chat_look_scope.dart';
import 'expiry_badge.dart' show ChatBubbleGeometry;
import 'kind_label.dart';
import 'message_body_text.dart';
import '../providers/message_body_provider.dart';
import '../../stickers/sticker_widgets.dart';

/// Resolves the original (replied-to) message row from Drift.
///
/// P7: the id a quote carries is a LOCAL id while the reply is still
/// unsent (the enqueue writes `replyToLocalId`) and becomes a SERVER id
/// once the dual-truth stamp lands — resolve BOTH, local first.
///
/// Watched, not read once: a delete for everyone that lands while the
/// quote is on screen turns it into "Message not available" at once.
final _originalMessageProvider = StreamProvider.autoDispose
    .family<MessagesTableData?, String>(
      (ref, id) => ref.read(appDatabaseProvider).messagesDao.watchByAnyId(id),
    );

/// Compact quote shown inside a message bubble (received) or above the
/// input bar (composing). Pass [compact] = true for the input bar.
///
/// **P7 / spec §3 — previews are DERIVED, never stored.** With
/// [replyToId] provided the quote resolves the original row from Drift and
/// renders a media-aware preview (photo/video thumbnail, voice duration,
/// document label); a TEXT parent's line comes from
/// `messageBodyProvider(messageId)` — the same read path as a bubble, so
/// an unresolved/gone parent renders the keyed geometry-preserving placeholder
/// (with lock/error only for terminal decrypt states), never a blank and never
/// raw ciphertext. Falls back to [messageType]
/// only to pick the label when the row isn't found locally.
///
/// [preview] is an OPTIONAL explicit label used solely by the input bar
/// (built in memory from the reply provider — never from storage).
class ReplyQuote extends ConsumerWidget {
  const ReplyQuote({
    super.key,
    this.preview,
    this.senderName,
    this.isMine = false,
    this.compact = false,
    this.messageType = 'text',
    this.decryptState = 'ready',
    this.ciphertextLength = 0,
    this.replyToId,
    this.conversationId,
    this.onCancel,
  });

  /// Optional EXPLICIT label (input bar only — in-memory source).
  final String? preview;
  /// Who wrote the quoted message. Null = looked up from the message itself.
  final String? senderName;
  final bool isMine;
  final bool compact;
  final String messageType;
  final String decryptState;
  final int ciphertextLength;

  /// SERVER id of the original (replied-to) message, if known.
  final String? replyToId;

  /// Needed to decrypt media thumbnails (conversation key lookup).
  final String? conversationId;
  final VoidCallback? onCancel;

  factory ReplyQuote.fromMessage(
    Message msg,
    String senderName, {
    bool isMine = false,
    bool compact = false,
    VoidCallback? onCancel,
  }) {
    final body = msg.decryptedBody;
    // Media previews should show a type label, not the (possibly empty) body
    final String? preview = switch (msg.type) {
      'image' => kMediaRowPhotoLabel,
      'video' => kMediaRowVideoLabel,
      'voice' => body?.startsWith('🎤') == true
          ? voiceBodyText(body)
          : kMediaRowVoiceLabel,
      'document' => body?.isNotEmpty == true ? body : kMediaRowDocumentLabel,
      'sticker' => 'Sticker',
      _ =>
        body == null
            ? null
            : body.length > 80
            ? '${body.substring(0, 80)}…'
            : body,
    };
    return ReplyQuote(
      preview: preview,
      senderName: senderName,
      isMine: isMine,
      compact: compact,
      messageType: msg.type,
      decryptState: msg.decryptState,
      ciphertextLength: msg.ciphertextLength,
      replyToId: msg.serverId ?? msg.localId,
      conversationId: msg.conversationId,
      onCancel: onCancel,
    );
  }

  static const _mediaTypes = {'image', 'video', 'voice', 'document', 'sticker'};

  /// Type guess when the original row isn't available locally.
  String get _fallbackType {
    if (_mediaTypes.contains(messageType)) return messageType;
    final p = preview;
    if (p != null) {
      if (p.startsWith('🎤')) return 'voice';
      if (p.startsWith('📷')) return 'image';
      if (p.startsWith('🎥')) return 'video';
      if (p.startsWith('📄')) return 'document';
    }
    return 'text';
  }

  /// Strips a leading media emoji ('🎤 ', '📷 ', …) from a preview string.
  static String _stripEmoji(String s) =>
      s.replaceFirst(RegExp(r'^(🎤|📷|🎥|📄)\s*'), '').trim();

  /// The preview line for a CONSTANT label (type labels + explicit input-bar
  /// label) — single line, ellipsised, 12px (the quote's typography).
  static Widget _line(String text, Color color) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(fontSize: AppType.caption1, color: color),
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // ── Resolve the original message from Drift (if we have its id) ─────
    MessagesTableData? original;
    final originalAsync = replyToId == null
        ? null
        : ref.watch(_originalMessageProvider(replyToId!));
    if (replyToId != null) {
      original = originalAsync!.asData?.value;
    }
    // Q1: a parent deleted for everyone reads like a missing one: "Message
    // not available", no icon, no thumbnail, nothing decrypted.
    final parentSender = original?.senderId;
    final parentDeleted = original?.isDeletedForEveryone == true;
    if (parentDeleted) original = null;
    final String resolvedType =
        parentDeleted ? 'text' : (original?.type ?? _fallbackType);

    // 12.5 F4: a reply to the album (its menu replies to the cover) quotes
    // the album's label. Any other item, replied to from the collage, still
    // says Photo / Video. shortcut: item 0 from the collage reads as the album.
    final albumId = original?.albumId;
    final isCover = original != null &&
        (original.localId == albumId || original.serverId == albumId);
    final albumRows = albumId == null || original == null || !isCover
        ? null
        : ref
              .watch(
                albumRowsProvider(
                  AlbumKey(original.conversationId, albumId),
                ),
              )
              .valueOrNull;
    final album = albumRows != null && albumRows.length >= 2
        ? albumRows
        : null;
    final albumPreview = album == null ? null : albumLabel(album);
    final cover = album?.first;

    // All quotes use the same token surface language as the floating
    // composer, regardless of whether they sit in a sent bubble or the input.
    final bg = context.t.surface2;

    // ── Text colours ────────────────────────────────────────────
    // Chat calm D2: marigold text is accentText (readable in both themes).
    final nameColor = context.t.accentText;
    final previewColor = context.t.ink.withValues(alpha: 0.80);
    final iconColor = context.t.inkSoft;

    // ── Preview line (P7 / spec §3: DERIVED, never a stored string) ────
    // An explicit [preview] (input bar, built in memory from the reply
    // provider) wins. Otherwise everything derives from the parent row:
    // media → CONSTANT type labels; voice/document → the session body
    // cache with a constant fallback (never blank); text → THE PROVIDER.
    final String? explicit = (preview == null || preview!.isEmpty)
        ? null
        : preview;
    final Widget previewLine;
    if (albumPreview != null &&
        (resolvedType == 'image' || resolvedType == 'video')) {
      previewLine = _line(albumPreview, previewColor);
    } else if (explicit != null) {
      previewLine = _line(explicit, previewColor);
    } else if (originalAsync?.hasValue == true && original == null) {
      // A completed lookup with no row means expiry, deletion, or no local copy.
      previewLine = _line('Message not available', context.t.inkSoft);
    } else {
      switch (resolvedType) {
        case 'image':
          previewLine = _line(kMediaRowPhotoLabel, previewColor);
        case 'video':
          previewLine = _line(kMediaRowVideoLabel, previewColor);
        case 'voice':
          // T9/P7: row bodies live in the session cache only.
          final origBody = original == null
              ? null
              : bodyCache.get(original.localId);
          final dur = _stripEmoji(voiceBodyText(origBody));
          previewLine = _line(
            dur.isNotEmpty && dur != kMediaRowVoiceLabel
                ? voiceMessageRowCopy(dur)
                : kMediaRowVoiceLabel,
            previewColor,
          );
        case 'document':
          final doc = original == null
              ? ''
              : _stripEmoji(bodyCache.get(original.localId) ?? '');
          previewLine =
              _line(doc.isNotEmpty ? doc : kMediaRowDocumentLabel, previewColor);
        case 'sticker':
          previewLine = _line('Sticker', previewColor);
        default:
          // text (or the parent row is gone): messageBodyProvider is the
          // single read path. A gone/unresolvable parent resolves null ⇒
          // the keyed geometry-preserving placeholder — never blank, never
          // raw ciphertext (spec §8 placeholder law; user ruling: never
          // re-introduce ciphertext printing in a quote).
          final parentId = original?.localId ?? replyToId;
          previewLine = parentId == null
              ? _line('Message', previewColor)
              : MessageBodyText(
                  messageId: parentId,
                  styleContext: 'preview',
                  decryptState: original?.decryptState ?? decryptState,
                  ciphertextLength:
                      original?.encryptedBody.length ?? ciphertextLength,
                  style: TextStyle(fontSize: AppType.caption1, color: previewColor),
                );
      }
    }

    final icon = resolvedType == 'sticker' ? null : kindIcon(resolvedType);

    // Thumbnail on the right for photo/video replies (needs the original row
    // — its server id — and the conversation id for the decryption key).
    // An album quotes its cover (F4).
    final thumbServerId = cover?.serverId ?? original?.serverId;
    final thumbIsVideo = (cover?.type ?? resolvedType) == 'video';
    final bool showThumb =
        (resolvedType == 'image' || resolvedType == 'video') &&
        thumbServerId != null &&
        conversationId != null;
    // §J2.5: a sticker quotes a 32 dp copy of itself.
    final stickerId = original?.localId ?? replyToId;
    final Widget? stickerThumbnail = resolvedType == 'sticker' &&
            stickerId != null
        ? stickerThumb(
            bodyCache.get(stickerId) ??
                ref.watch(messageBodyProvider(stickerId)).valueOrNull,
            32,
          )
        : null;

    // Blank while it loads, no line at all when nobody can tell.
    final String? name;
    if (senderName != null) {
      name = senderName;
    } else if (parentSender == null) {
      name = originalAsync?.hasValue == true ? null : '';
    } else {
      final me = ref.watch(currentUserIdProvider);
      final known = ref.watch(userNameProvider(parentSender));
      name = me.valueOrNull == parentSender
          ? 'You'
          : known.isLoading || me.isLoading
          ? ''
          : known.valueOrNull ?? 'Unknown';
    }

    final textColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (name != null) ...[
          Text(
            name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppType.caption1,
              fontWeight: FontWeight.w600,
              color: nameColor,
            ),
          ),
          const SizedBox(height: 2),
        ],
        previewLine,
      ],
    );

    // Where the chat hides its messages: a bar per line, no picture. The ✕
    // stays.
    Widget hide(Widget child) => HiddenContent(as: HiddenAs.bars, child: child);

    // Composer: 8 dp inside a card with 32 dp corners, so 24 here (C24), with
    // the message field's 16 before the text. In the chat: the bubble's 12.
    Widget quote = Container(
      constraints: BoxConstraints(minHeight: compact ? 48 : 0),
      margin: EdgeInsets.only(bottom: compact ? 0 : ChatBubbleGeometry.runGap),
      padding: compact
          ? EdgeInsets.only(left: 16, right: onCancel == null ? 16 : 0)
          : const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(
          compact ? WarmPopTokens.radiusXl : WarmPopTokens.radiusSm,
        ),
      ),
      // On top, so the 48 dp ✕ ends exactly at the card's edge.
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(
          compact ? WarmPopTokens.radiusXl : WarmPopTokens.radiusSm,
        ),
        border: Border.all(color: context.t.line),
      ),
      child: Row(
        mainAxisSize: compact ? MainAxisSize.max : MainAxisSize.min,
        children: [
          if (icon != null) ...[
            hide(Icon(icon, size: 16, color: iconColor)),
            const SizedBox(width: 6),
          ],
          // Compact (input bar): stretch full width so the cancel
          // button sits at the right edge. Bubble quote: size to content.
          if (compact)
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: hide(textColumn),
              ),
            )
          else
            Flexible(child: hide(textColumn)),
          if (stickerThumbnail != null) ...[
            const SizedBox(width: 8),
            hide(stickerThumbnail),
          ],
          if (showThumb) ...[
            const SizedBox(width: 8),
            hide(
              _QuoteThumb(
                conversationId: conversationId!,
                serverId: thumbServerId,
                isVideo: thumbIsVideo,
                iconColor: iconColor,
              ),
            ),
          ],
          if (onCancel != null)
            IconButton(
              tooltip: 'Cancel reply',
              icon: Icon(AppIcons.close, size: 18, color: previewColor),
              onPressed: onCancel,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            ),
        ],
      ),
    );

    if (!compact) {
      // Size to content, capped at 78% of the screen width.
      quote = ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.78,
        ),
        child: IntrinsicWidth(child: quote),
      );
    }

    return quote;
  }
}

/// 36x36 rounded decrypted thumbnail for photo/video reply quotes.
class _QuoteThumb extends ConsumerWidget {
  const _QuoteThumb({
    required this.conversationId,
    required this.serverId,
    required this.isVideo,
    required this.iconColor,
  });

  final String conversationId;
  final String serverId;
  final bool isVideo;
  final Color iconColor;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final thumbAsync = ref.watch(
      mediaFileProvider(MediaRef(conversationId, serverId, thumb: true)),
    );

    final placeholder = Container(
      width: 36,
      height: 36,
      color: context.t.ink.withValues(alpha: 0.15),
      child: Icon(
        isVideo ? AppIcons.video : AppIcons.photo,
        size: 18,
        color: iconColor,
      ),
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        width: 36,
        height: 36,
        child: thumbAsync.when(
          loading: () => placeholder,
          error: (_, __) => placeholder,
          data: (media) => media == null
              ? placeholder
              : Image.file(
                  media.file,
                  width: 36,
                  height: 36,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => placeholder,
                ),
        ),
      ),
    );
  }
}
