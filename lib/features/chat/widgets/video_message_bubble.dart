import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/format_utils.dart';
import '../../../core/utils/media_utils.dart';
import '../../../features/chat/providers/chat_provider.dart';
import '../../../features/media/providers/media_downloads_provider.dart';
import '../../../features/media/providers/media_viewer_providers.dart';
import '../../../features/media/screens/media_viewer_screen.dart';
import '../chat_viewer_items.dart';
import 'expiry_badge.dart';
import 'media_download.dart';
import 'media_hero.dart';
import 'media_retry.dart';
import 'media_upload_disc.dart';
import 'why_sheet.dart';

class VideoMessageBubble extends ConsumerStatefulWidget {
  const VideoMessageBubble({
    super.key,
    required this.conversationId,
    required this.serverId,
    required this.isMine,
    required this.isDark,
    this.runStart = true,
    this.status,
    this.createdAt,
    this.senderName = '',
    this.localId,
    this.onTileTap,
    this.tileLabel,
    this.onDownload,
  });

  /// Set = an album tile (12.5 D3): no bubble shell, and a tap opens the
  /// album instead of the viewer.
  final VoidCallback? onTileTap;
  final String? tileLabel;

  /// Set = the album around this tile has the one pill, and downloads.
  final VoidCallback? onDownload;

  final String conversationId;
  final String serverId;
  final bool isMine;
  final bool isDark;
  final bool runStart;
  final String? status;
  final DateTime? createdAt;
  final String senderName;
  final String? localId;

  @override
  ConsumerState<VideoMessageBubble> createState() => _VideoMessageBubbleState();
}

class _VideoMessageBubbleState extends ConsumerState<VideoMessageBubble> {
  double _aspectRatio = 16 / 9;

  @override
  Widget build(BuildContext context) {
    final thumbRef = MediaRef(
      widget.conversationId,
      widget.serverId,
      thumb: true,
    );
    final thumbAsync = ref.watch(mediaFileProvider(thumbRef));
    Widget unavailable() => ColoredBox(
      color: context.t.surface2,
      child: MediaRetry(
        media: thumbRef,
        what: kMediaRowVideoLabel,
        icon: AppIcons.videoGone,
        explain: widget.onTileTap == null,
      ),
    );

    // F: a flat box with the video glyph until the poster lands.
    Widget skeleton() => Center(
      child: Icon(AppIcons.video, size: 28, color: context.t.inkFaint),
    );
    Widget expired(DateTime? expiresAt) => MediaEndedNote.gone(
      kMediaRowVideoLabel,
      explain: widget.onTileTap == null,
      sentAt: widget.createdAt,
      expiresAt: expiresAt,
    );
    final fullRef = MediaRef(widget.conversationId, widget.serverId);

    Widget content = thumbAsync.when(
      loading: skeleton,
      error: (_, __) => unavailable(),
      data: (media) {
        final durationSec = media?.durationSeconds ?? 0;
        // Purged on the server for sure: nothing was asked for, no retry.
        final gone = isPastRetention('video', widget.createdAt);
        if (media == null && !gone) return unavailable();
        final state = watchFullMedia(ref, fullRef);

        // ── Expired state ──────────────────────────────────────
        // C10: only a video that isn't on the phone can be expired. Its
        // poster alone doesn't count, and an unknown row says nothing yet.
        final ended = media == null
            ? gone
            : state.missing && (gone || isExpired(media.expiresAt));
        if (state.file == null && ended) return expired(media?.expiresAt);
        final w = media?.width ?? 0;
        final h = media?.height ?? 0;
        if (w > 0 && h > 0) _aspectRatio = w / h;

        // Not the poster: it would be sharp for a moment, then blurred.
        if (state.asking) return skeleton();

        // Only on a positive "not on disk": an unknown row keeps Play.
        // An own video on its way out is here, whatever its row says.
        final missing = state.missing && widget.localId == null;
        if (missing) {
          switch (state.ended) {
            case MediaBlobStatus.expired || MediaBlobStatus.deadLink:
              return expired(media?.expiresAt);
            case MediaBlobStatus.cantDecrypt || MediaBlobStatus.failedCheck:
              return MediaEndedNote.locked(
                kMediaRowVideoLabel,
                failedCheck: state.ended == MediaBlobStatus.failedCheck,
                explain: widget.onTileTap == null,
              );
            case MediaBlobStatus.other || null:
          }
        }

        final what = widget.tileLabel ?? kMediaRowVideoLabel;
        void download() => widget.onDownload != null
            ? widget.onDownload!()
            : downloadMedia(context, ref, [fullRef]);

        return Semantics(
          button: true,
          label: !missing
              ? widget.tileLabel ?? 'Open video'
              : state.running
              ? what
              : notDownloadedLabel(
                  what,
                  media?.fileSize,
                  failed: state.failed,
                ),
          child: GestureDetector(
            // Opens at once: the video is on the phone.
            onTap: missing
                ? (state.running ? null : download)
                : widget.onTileTap ?? () => pushMediaViewer(
              context,
              chatViewerArgs(ref, MediaViewerArgs(
                conversationId: widget.conversationId,
                serverId: widget.serverId,
                mediaType: 'video',
                senderName: widget.isMine
                    ? 'You'
                    : widget.senderName.isEmpty
                    ? kMediaRowVideoLabel
                    : widget.senderName,
                timestamp: widget.createdAt ?? DateTime.now(),
                heroTag: mediaHeroTag(widget.serverId),
                thumbPath: media?.file.path,
              )),
            ),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // No poster (only the video is left): the bubble's flat fill.
                if (media != null) MediaHero(
                  tag: mediaHeroTag(widget.serverId),
                  child: MediaReveal(
                    preview: media.file,
                    hidden: missing,
                    broken: Container(
                      color: context.t.surface2,
                      child: Center(
                        child: Icon(
                          AppIcons.photoGone,
                          color: context.t.inkFaint,
                        ),
                      ),
                    ),
                  ),
                ),
                if (widget.localId != null)
                  Center(
                    child: MediaUploadControl(
                      localId: widget.localId!,
                      status: widget.status,
                      kind: 'Video',
                    ),
                  )
                else
                  MediaPillSlot(
                    child: !missing
                        ? const MediaDisc(icon: AppIcons.play)
                        : widget.onDownload != null || state.ended == null
                        ? null
                        : MediaDownloadPill(
                            what: what,
                            label: downloadSizeLabel(media?.fileSize),
                            download: state.download,
                            onStart: download,
                            onCancel: () => ref
                                .read(mediaDownloadsProvider.notifier)
                                .cancel([fullRef]),
                          ),
                  ),
                // E2: the length. The size is in the download pill.
                Positioned(
                  left: 8,
                  bottom: 8,
                  // Its text joins the tile's label (album D7: "… 0:14").
                  child: MediaOverlayPill(
                    child: Text(
                      formatMmSs(durationSec),
                      style: const TextStyle(
                        fontSize: ChatBubbleGeometry.timestampFontSize,
                        height: ChatBubbleGeometry.timestampLineHeight,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (widget.onTileTap != null) return content;
    final width = ChatBubbleGeometry.attachmentWidthOf(context);
    // E1/E2: edge to edge, B1 radius, no border.
    return ChatBubbleFrame(
      isMine: widget.isMine,
      runStart: widget.runStart,
      padding: EdgeInsets.zero,
      background: context.t.surface2,
      border: const Border(),
      child: SizedBox(
        width: width,
        height: ChatBubbleGeometry.mediaHeight(width, _aspectRatio),
        child: content,
      ),
    );
  }
}
