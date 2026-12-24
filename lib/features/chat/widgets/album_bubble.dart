
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/media_utils.dart';
import '../../../core/widgets/change_motion.dart';
import '../../../domain/entities/message.dart';
import '../../media/providers/media_downloads_provider.dart';
import '../../media/providers/media_viewer_providers.dart';
import '../providers/chat_provider.dart';
import '../providers/upload_progress_provider.dart';
import 'expiry_badge.dart';
import 'image_message_bubble.dart';
import 'media_download.dart';
import 'video_message_bubble.dart';

/// C16 (12.5): one bubble for 2–20 photos and videos sent together. The
/// tiles scroll sideways; the count, time and expiry pills stay put. Each
/// tile is the single photo/video bubble in tile mode, so its states are
/// that bubble's rules, not a copy.
class AlbumBubble extends ConsumerStatefulWidget {
  const AlbumBubble({
    super.key,
    required this.rows,
    required this.isMine,
    this.runStart = true,
    this.senderName = '',
    this.onOpen,
    this.jump,
  });

  /// In album order (grouping sorts them).
  final List<Message> rows;
  final bool isMine;
  final bool runStart;
  final String senderName;

  /// Tap on tile i (D5).
  final ValueChanged<int>? onOpen;

  /// C14: a jump to one photo. A new [token] moves the strip to [tile] and
  /// pulses it.
  final ({int tile, int token})? jump;

  @override
  ConsumerState<AlbumBubble> createState() => _AlbumBubbleState();
}

class _AlbumBubbleState extends ConsumerState<AlbumBubble> {
  static const _pad = 4.0;
  static const _gap = 4.0;

  final _strip = ScrollController();
  int? _jumpToken;

  /// The tile jumped to and its offset. Previews that load late change the
  /// tile widths, so it is kept in place until the reader moves the strip.
  int? _held;
  double? _heldAt;
  final _pulses = <int, int>{};

  @override
  void dispose() {
    _strip.dispose();
    super.dispose();
  }

  void _hold(List<double> widths, double view) {
    final jump = widget.jump;
    if (jump != null && jump.token != _jumpToken) {
      _jumpToken = jump.token;
      _held = jump.tile;
      _heldAt = null;
    }
    final i = _held;
    if (i == null || i < 0 || i >= widths.length) return;
    final left = widths.take(i).fold(_pad, (x, w) => x + w + _gap);
    final at = left + widths[i] / 2 - view / 2;
    if (at == _heldAt) return;
    final first = _heldAt == null;
    _heldAt = at;
    WidgetsBinding.instance.addPostFrameCallback((_) => _show(i, at, first));
  }

  Future<void> _show(int tile, double at, bool first) async {
    if (!mounted || !_strip.hasClients) return;
    final to = at.clamp(0.0, _strip.position.maxScrollExtent);
    if (!first || MediaQuery.disableAnimationsOf(context)) {
      _strip.jumpTo(to);
    } else {
      await _strip.animateTo(
        to,
        duration: WarmPopTokens.motionBase,
        curve: WarmPopTokens.curveMove,
      );
    }
    if (first && mounted) {
      setState(() => _pulses[tile] = (_pulses[tile] ?? 0) + 1);
    }
  }

  Widget _pill(List<_Waiting> waiting, VoidCallback onStart) {
    final running = [
      for (final w in waiting)
        if (w.download != null && !w.download!.failed) w,
    ];
    final what = countLabel(
      photos: waiting.where((w) => !w.video).length,
      videos: waiting.where((w) => w.video).length,
    );
    final known = waiting.every((w) => w.bytes > 0);
    final size = known
        ? downloadSizeLabel(waiting.fold<int>(0, (n, w) => n + w.bytes))
        : null;
    // By size, so one long video isn't "one of five".
    var part = 0.0, whole = 0.0;
    for (final w in running) {
      final weight = known ? w.bytes.toDouble() : 1.0;
      part += w.download!.progress * weight;
      whole += weight;
    }
    return MediaDownloadPill(
      what: what,
      label: [?size, what].join(' · '),
      spoken: ['Download $what', ?size].join(', '),
      download: running.isNotEmpty
          ? MediaDownload(part / whole)
          : waiting.any((w) => w.download?.failed ?? false)
          ? const MediaDownload(0, failed: true)
          : null,
      onStart: onStart,
      onCancel: () => ref.read(mediaDownloadsProvider.notifier).cancel([
        for (final w in running) w.ref,
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final isMine = widget.isMine;
    final senderName = widget.senderName;
    // A5: width A2, tiles 0.72 × width tall.
    final width = ChatBubbleGeometry.attachmentWidthOf(context);
    final tileHeight = ChatBubbleGeometry.albumTileHeight(width) - 2 * _pad;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final inputs = [
      for (final m in rows) mediaBubbleInputs(ref, m, isMine: isMine),
    ];
    // The tiles watch the same thumbnails; this reads the size.
    final metas = [
      for (var i = 0; i < rows.length; i++)
        inputs[i].mediaId == null
            ? null
            : ref
                  .watch(
                    mediaFileProvider(
                      MediaRef(
                        rows[i].conversationId,
                        inputs[i].mediaId!,
                        thumb: true,
                      ),
                    ),
                  )
                  .valueOrNull,
    ];

    final widths = [
      for (final meta in metas)
        (tileHeight *
                ((meta?.width ?? 0) > 0 && (meta?.height ?? 0) > 0
                    ? meta!.width! / meta.height!
                    : 1.0))
            .clamp(100.0, width - 40),
    ];
    _hold(widths, width);

    // C9a: one pill for what isn't here. Files that already came in stay
    // counted until the last one is done, so the pill never changes width.
    final waiting = <_Waiting>[];
    for (var i = 0; i < rows.length; i++) {
      final id = inputs[i].mediaId;
      final meta = metas[i];
      // No preview = the tile offers its own retry; an own send is here.
      if (id == null || meta == null || inputs[i].uploadLocalId != null) {
        continue;
      }
      final m = rows[i];
      final media = MediaRef(m.conversationId, id);
      final full = watchFullMedia(ref, media);
      final download = ref.watch(
        mediaDownloadsProvider.select((d) => d[media.blobId]),
      );
      final canLoad =
          full.missing &&
          full.ended == MediaBlobStatus.other &&
          !isPastRetention(m.type, m.createdAt) &&
          !isExpired(meta.expiresAt);
      // Failed because it is gone for good: its tile says so, no Try again.
      if (!canLoad && (download == null || download.failed)) continue;
      waiting.add((
        ref: media,
        bytes: meta.fileSize ?? 0,
        video: m.type == 'video',
        download: download,
      ));
    }
    final refs = [for (final w in waiting) w.ref];
    void downloadAll() => downloadMedia(context, ref, refs);

    Widget tile(int i) {
      final m = rows[i];
      final input = inputs[i];
      final video = m.type == 'video';
      final label = albumTileLabel(
        index: i,
        count: rows.length,
        video: video,
        sending: input.uploadLocalId != null && input.status != 'failed',
        failed: input.status == 'failed',
      );
      void open() => widget.onOpen?.call(i);
      final Widget child;
      if (input.mediaId == null) {
        child = ColoredBox(color: context.t.surface2);
      } else if (video) {
        child = VideoMessageBubble(
          conversationId: m.conversationId,
          serverId: input.mediaId!,
          isMine: isMine,
          isDark: isDark,
          status: input.status,
          createdAt: m.createdAt,
          senderName: senderName,
          localId: input.uploadLocalId,
          onTileTap: open,
          tileLabel: label,
          onDownload: downloadAll,
        );
      } else {
        child = ImageMessageBubble(
          conversationId: m.conversationId,
          serverId: input.mediaId!,
          isMine: isMine,
          isDark: isDark,
          status: input.status,
          createdAt: m.createdAt,
          senderName: senderName,
          localId: input.uploadLocalId,
          onTileTap: open,
          tileLabel: label,
          onDownload: downloadAll,
        );
      }
      // Loading / ended tiles have no tap of their own; buttons on a tile
      // (cancel, Try again) win the arena first.
      return GestureDetector(
        key: ValueKey(m.localId),
        behavior: HitTestBehavior.opaque,
        onTap: open,
        child: ClipRRect(
          // C7 / E5: inner radius 10.
          borderRadius: BorderRadius.circular(WarmPopTokens.radiusSm),
          child: SizedBox(
            width: widths[i],
            height: tileHeight,
            child: FlashOnChange(
              trigger: _pulses[i],
              builder: (context, flash) => Stack(
                fit: StackFit.expand,
                children: [
                  child,
                  if (flash > 0)
                    IgnorePointer(
                      key: const ValueKey('album-tile-pulse'),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: context.t.accent.withValues(alpha: .3 * flash),
                          borderRadius: BorderRadius.circular(
                            WarmPopTokens.radiusSm,
                          ),
                          border: Border.all(
                            color: context.t.accent.withValues(alpha: flash),
                            width: 3,
                          ),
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

    return ChatBubbleFrame(
      isMine: isMine,
      runStart: widget.runStart,
      padding: EdgeInsets.zero,
      border: const Border(),
      child: Stack(
        children: [
          SizedBox(
            width: width,
            height: tileHeight + 2 * _pad,
            // D8: no flight from the chat into the collage.
            child: HeroMode(
              enabled: false,
              child: NotificationListener<UserScrollNotification>(
                onNotification: (_) {
                  _held = null;
                  return false;
                },
                // Every width is known up front, so a jump (C14) lands on a
                // tile that was never built.
                child: ListView.builder(
                  controller: _strip,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.all(_pad),
                  itemCount: rows.length,
                  itemExtentBuilder: (i, _) => i < rows.length
                      ? widths[i] + (i < rows.length - 1 ? _gap : 0)
                      : null,
                  itemBuilder: (_, i) => Padding(
                    padding: EdgeInsets.only(
                      right: i < rows.length - 1 ? _gap : 0,
                    ),
                    child: tile(i),
                  ),
                ),
              ),
            ),
          ),
          Positioned.fill(
            child: MediaPillSlot(
              child: waiting.isEmpty ? null : _pill(waiting, downloadAll),
            ),
          ),
          Positioned(
            top: 8,
            right: 8,
            child: ExcludeSemantics(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 56, maxHeight: 22),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: MediaOverlayPill(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(AppIcons.photos, size: 11),
                        const SizedBox(width: 3),
                        Text(
                          '${rows.length}',
                          style: const TextStyle(
                            fontSize: ChatBubbleGeometry.timestampFontSize,
                            height: ChatBubbleGeometry.timestampLineHeight,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

typedef _Waiting = ({
  MediaRef ref,
  int bytes,
  bool video,
  MediaDownload? download,
});

/// "3 photos", "1 video", or "4 items" for a mix.
String countLabel({required int photos, required int videos}) {
  final n = photos + videos;
  final one = videos == 0
      ? 'photo'
      : photos == 0
      ? 'video'
      : 'item';
  return n == 1 ? '1 $one' : '$n ${one}s';
}

/// D2: an album's ticks = the least advanced item; a clock until all are
/// sent. Read by the time line under the run (chat calm B2).
String albumStatus(List<({String? mediaId, String? uploadLocalId, String status})> inputs) {
  const rank = {'sent': 1, 'delivered': 2, 'read': 3};
  final least = inputs
      .map((x) => x.status)
      .reduce((a, b) => (rank[a] ?? 0) <= (rank[b] ?? 0) ? a : b);
  return (rank[least] ?? 0) == 0 ? 'pending' : least;
}

/// D7: "Photo 1 of 5" / "Video 2 of 5", plus the tile's state. A video
/// tile's length chip adds its own text ("0:14") to the same node.
String albumTileLabel({
  required int index,
  required int count,
  required bool video,
  bool sending = false,
  bool failed = false,
}) {
  final kind = video ? kMediaRowVideoLabel : kMediaRowPhotoLabel;
  return [
    '$kind ${index + 1} of $count',
    if (sending) 'sending',
    if (failed) 'not sent',
  ].join(', ');
}
