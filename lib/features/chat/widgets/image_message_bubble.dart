import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/media_utils.dart';
import '../../../features/chat/providers/chat_provider.dart';
import '../../../features/media/providers/media_viewer_providers.dart';
import '../../../features/media/screens/media_viewer_screen.dart';
import '../chat_viewer_items.dart';
import 'expiry_badge.dart';
import 'media_retry.dart';
import 'media_upload_disc.dart';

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
  });

  /// Set = an album tile (12.5 D3): no bubble shell or own expiry badge,
  /// and a tap opens the album instead of the viewer.
  final VoidCallback? onTileTap;
  final String? tileLabel;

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

  Widget _expired() => _BubbleWrapper(
    bare: widget.onTileTap != null,
    isMine: widget.isMine,
    runStart: widget.runStart,
    child: const _MediaBox(
      child: ExpiredPlaceholder(
        glyph: Icons.timer_off_outlined,
        decorate: false,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    // Purged on the server for sure: no download, no retry.
    if (isPastRetention('image', widget.createdAt)) return _expired();
    final thumbRef = MediaRef(
      widget.conversationId,
      widget.serverId,
      thumb: true,
    );
    final thumbAsync = ref.watch(mediaFileProvider(thumbRef));

    return thumbAsync.when(
      loading: () => _BubbleWrapper(
        bare: widget.onTileTap != null,
        isMine: widget.isMine,
        runStart: widget.runStart,
        child: const _ImageSkeleton(),
      ),
      error: (_, __) => _BubbleWrapper(
        bare: widget.onTileTap != null,
        isMine: widget.isMine,
        runStart: widget.runStart,
        child: _ImageUnavailable(retry: thumbRef),
      ),
      data: (media) {
        if (media == null) {
          return _BubbleWrapper(
            bare: widget.onTileTap != null,
            isMine: widget.isMine,
            runStart: widget.runStart,
            child: _ImageUnavailable(retry: thumbRef),
          );
        }

        // ── Expiry check ───────────────────────────────────────
        final expiresAt = media.expiresAt;
        if (isExpired(expiresAt)) return _expired();

        if (media.width != null &&
            media.height != null &&
            media.width! > 0 &&
            media.height! > 0) {
          _aspectRatio = media.width! / media.height!;
        }

        final expiryLabel = compactExpiryLabel(expiresAt);
        final local = ref.watch(
          mediaFullLocalProvider(
            MediaRef(widget.conversationId, widget.serverId),
          ),
        );
        // Only on a positive "not on disk": an unknown row says nothing.
        // E1 (D-4 A): no disc; the label still says it, the viewer downloads.
        final notDownloaded = local.hasValue && local.value == null;
        final full = local.valueOrNull;
        final thumbImage = Image.file(
          media.file,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => const _ImageUnavailable(),
        );

        final hero = Hero(
          tag: mediaHeroTag(widget.serverId),
          // Downloaded: the full photo at bubble size, so it
          // is never the small thumbnail blown up.
          child: full == null
              ? thumbImage
              : Image.file(
                  full,
                  fit: BoxFit.cover,
                  // A collage tile can be the full screen width.
                  cacheWidth:
                      ((widget.onTileTap != null
                                  ? MediaQuery.sizeOf(context).width
                                  : ChatBubbleGeometry.attachmentWidthOf(
                                      context,
                                    )) *
                              MediaQuery.devicePixelRatioOf(context))
                          .round(),
                  frameBuilder: (_, child, frame, sync) =>
                      sync || frame != null ? child : thumbImage,
                  errorBuilder: (_, __, ___) => thumbImage,
                ),
        );

        // ── actual bubble ──────────────────────────────────────
        return Semantics(
          button: true,
          label:
              widget.tileLabel ??
              (notDownloaded ? 'Open image, not downloaded' : 'Open image'),
          child: GestureDetector(
            // Opens at once on the thumbnail; the viewer loads the full file.
            onTap: widget.onTileTap ?? () => _openFullScreen(media.file),
            child: _BubbleWrapper(
              bare: widget.onTileTap != null,
              isMine: widget.isMine,
              runStart: widget.runStart,
              child: Stack(
                // A tile is sized by the album; the photo covers it.
                fit: widget.onTileTap != null
                    ? StackFit.expand
                    : StackFit.loose,
                children: [
                  if (widget.onTileTap != null)
                    hero
                  else
                    _MediaBox(aspect: _aspectRatio, child: hero),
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
                  // Expiry badge — top right (an album shows one for all)
                  if (expiryLabel != null && widget.onTileTap == null)
                    ExpiryBadge(label: expiryLabel),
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
  const _ImageSkeleton();

  @override
  Widget build(BuildContext context) => _MediaBox(
    child: Center(
      child: Icon(Icons.photo_outlined, size: 28, color: context.t.inkFaint),
    ),
  );
}

class _ImageUnavailable extends StatelessWidget {
  const _ImageUnavailable({this.retry});

  /// Set when the load came back empty (a retry can help, not a bad file).
  final MediaRef? retry;

  @override
  Widget build(BuildContext context) {
    return _MediaBox(
      child: ColoredBox(
        color: context.t.surface2,
        child: Center(
          child: retry == null
              ? Icon(Icons.broken_image_outlined, color: context.t.inkFaint)
              : MediaRetry(
                  media: retry!,
                  what: kMediaRowPhotoLabel,
                  icon: Icons.broken_image_outlined,
                ),
        ),
      ),
    );
  }
}
