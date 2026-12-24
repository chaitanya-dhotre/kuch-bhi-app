import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/tokens.dart';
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

class ImageMessageBubble extends ConsumerStatefulWidget {
  const ImageMessageBubble({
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

  /// Set = an album tile (12.5 D3): no bubble shell, and a tap opens
  /// the album instead of the viewer.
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
  ConsumerState<ImageMessageBubble> createState() => _ImageMessageBubbleState();
}

class _ImageMessageBubbleState extends ConsumerState<ImageMessageBubble> {
  double _aspectRatio = 4 / 3;

  void _openFullScreen(File thumb) {
    pushMediaViewer(
      context,
      chatViewerArgs(
        ref,
        MediaViewerArgs(
          conversationId: widget.conversationId,
          serverId: widget.serverId,
          mediaType: 'image',
          senderName: widget.isMine
              ? 'You'
              : widget.senderName.isEmpty
              ? kMediaRowPhotoLabel
              : widget.senderName,
          timestamp: widget.createdAt ?? DateTime.now(),
          heroTag: mediaHeroTag(widget.serverId),
          thumbPath: thumb.path,
        ),
      ),
    );
  }

  Widget _shell(Widget child) => _BubbleWrapper(
    bare: widget.onTileTap != null,
    isMine: widget.isMine,
    runStart: widget.runStart,
    child: child,
  );

  Widget _expired(DateTime? expiresAt) => _shell(
    _MediaBox(
      child: MediaEndedNote.gone(
        kMediaRowPhotoLabel,
        explain: widget.onTileTap == null,
        sentAt: widget.createdAt,
        expiresAt: expiresAt,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final thumbRef = MediaRef(
      widget.conversationId,
      widget.serverId,
      thumb: true,
    );
    final thumbAsync = ref.watch(mediaFileProvider(thumbRef));
    final fullRef = MediaRef(widget.conversationId, widget.serverId);

    return thumbAsync.when(
      loading: () => _shell(const _ImageSkeleton()),
      error: (_, __) => _shell(
        _ImageUnavailable(retry: thumbRef, explain: widget.onTileTap == null),
      ),
      data: (media) {
        // Purged on the server for sure: nothing was asked for, no retry.
        final gone = isPastRetention('image', widget.createdAt);
        final state = media == null && !gone
            ? const FullMedia(missing: true)
            : watchFullMedia(ref, fullRef);
        final full = state.file;
        // C10: only a photo that isn't on the phone can be expired. Its small
        // preview alone doesn't count, and an unknown row says nothing yet.
        final ended = media == null
            ? gone
            : state.missing && (gone || isExpired(media.expiresAt));
        if (full == null && ended) return _expired(media?.expiresAt);
        final small = media?.file ?? full;
        if (small == null) {
          return _shell(
            _ImageUnavailable(
              retry: thumbRef,
              explain: widget.onTileTap == null,
            ),
          );
        }
        final w = media?.width ?? 0;
        final h = media?.height ?? 0;
        if (w > 0 && h > 0) _aspectRatio = w / h;

        // Not the preview: it would be sharp for a moment, then blurred.
        if (state.asking) return _shell(_ImageSkeleton(aspect: _aspectRatio));

        // Only on a positive "not on disk": an unknown row says nothing.
        // An own photo on its way out is here, whatever its row says.
        final missing = state.missing && widget.localId == null;
        if (missing) {
          switch (state.ended) {
            case MediaBlobStatus.expired || MediaBlobStatus.deadLink:
              return _expired(media?.expiresAt);
            case MediaBlobStatus.cantDecrypt || MediaBlobStatus.failedCheck:
              return _shell(
                _MediaBox(
                  child: MediaEndedNote.locked(
                    kMediaRowPhotoLabel,
                    failedCheck: state.ended == MediaBlobStatus.failedCheck,
                    explain: widget.onTileTap == null,
                  ),
                ),
              );
            case MediaBlobStatus.other || null:
          }
        }

        // [width]: what the photo is decoded for. Downloaded, it is the full
        // photo at that size, never the small thumbnail blown up.
        Widget hero(double width) => MediaHero(
          tag: mediaHeroTag(widget.serverId),
          child: MediaReveal(
            preview: small,
            hidden: missing,
            sharp: full == null ? null : photoAt(context, full, width),
            broken: const _ImageUnavailable(),
          ),
        );

        final what = widget.tileLabel ?? kMediaRowPhotoLabel;
        void download() => widget.onDownload != null
            ? widget.onDownload!()
            : downloadMedia(context, ref, [fullRef]);

        // ── actual bubble ──────────────────────────────────────
        return Semantics(
          button: true,
          label: !missing
              ? widget.tileLabel ?? 'Open photo'
              : state.running
              ? what
              : notDownloadedLabel(
                  what,
                  media?.fileSize,
                  failed: state.failed,
                ),
          child: GestureDetector(
            // Opens at once: the photo is on the phone.
            onTap: !missing
                ? widget.onTileTap ?? () => _openFullScreen(small)
                : state.running
                ? null
                : download,
            child: _shell(
              Stack(
                // A tile is sized by the album; the photo covers it.
                fit: widget.onTileTap != null
                    ? StackFit.expand
                    : StackFit.loose,
                children: [
                  if (widget.onTileTap != null)
                    // Outside the hero: its box changes all through a flight.
                    LayoutBuilder(
                      builder: (_, box) =>
                          hero(coverWidth(box.biggest, _aspectRatio)),
                    )
                  else
                    _MediaBox(
                      aspect: _aspectRatio,
                      child: hero(bubblePhotoWidth(context, _aspectRatio)),
                    ),
                  Positioned.fill(
                    child: MediaPillSlot(
                      child: missing && state.ended != null &&
                              widget.onDownload == null
                          ? MediaDownloadPill(
                              what: what,
                              label: downloadSizeLabel(media?.fileSize),
                              download: state.download,
                              onStart: download,
                              onCancel: () => ref
                                  .read(mediaDownloadsProvider.notifier)
                                  .cancel([fullRef]),
                            )
                          : null,
                    ),
                  ),
                  if (widget.localId != null)
                    Positioned.fill(
                      child: Center(
                        child: MediaUploadControl(
                          localId: widget.localId!,
                          status: widget.status,
                          kind: 'Photo',
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

// ── Bubble wrapper ──────────────────────────────────────────────────────────

class _BubbleWrapper extends StatelessWidget {
  const _BubbleWrapper({
    required this.isMine,
    required this.child,
    this.runStart = true,
    this.bare = false,
  });

  final bool isMine;
  final bool runStart;
  final Widget child;

  /// An album tile: the album draws the shell.
  final bool bare;

  @override
  Widget build(BuildContext context) {
    if (bare) return child;
    // E1: edge to edge, radius from B1, no border, no fill behind it.
    return ChatBubbleFrame(
      isMine: isMine,
      runStart: runStart,
      padding: EdgeInsets.zero,
      background: context.t.surface2,
      border: const Border(),
      child: child,
    );
  }
}

/// A2 × A3: the one box a photo, its placeholder and its ended states use.
class _MediaBox extends StatelessWidget {
  const _MediaBox({required this.child, this.aspect = 4 / 3});

  final Widget child;
  final double aspect;

  @override
  Widget build(BuildContext context) {
    final w = ChatBubbleGeometry.attachmentWidthOf(context);
    return SizedBox(
      width: w,
      height: ChatBubbleGeometry.mediaHeight(w, aspect),
      child: child,
    );
  }
}

/// F: before the preview, a flat box in the final size with a photo glyph.
class _ImageSkeleton extends StatelessWidget {
  const _ImageSkeleton({this.aspect = 4 / 3});
  final double aspect;

  @override
  Widget build(BuildContext context) => _MediaBox(
    aspect: aspect,
    child: Center(
      child: Icon(AppIcons.photo, size: 28, color: context.t.inkFaint),
    ),
  );
}

class _ImageUnavailable extends StatelessWidget {
  const _ImageUnavailable({this.retry, this.explain = true});

  /// Set when the load came back empty (a retry can help, not a bad file).
  final MediaRef? retry;
  final bool explain;

  @override
  Widget build(BuildContext context) {
    return _MediaBox(
      child: ColoredBox(
        color: context.t.surface2,
        child: Center(
          child: retry == null
              ? Icon(AppIcons.photoGone, color: context.t.inkFaint)
              : MediaRetry(
                  media: retry!,
                  what: kMediaRowPhotoLabel,
                  icon: AppIcons.photoGone,
                  explain: explain,
                ),
        ),
      ),
    );
  }
}
