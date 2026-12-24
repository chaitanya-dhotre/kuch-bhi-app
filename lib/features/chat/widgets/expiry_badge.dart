import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/theme/app_icons.dart';
import '../../../core/theme/tokens.dart';
import 'chat_look_scope.dart';
import 'delivery_tick.dart';

/// The fullscreen viewer's line: how long the server keeps its copy (null
/// without a date, or once it has passed). It only shows when the file is
/// already on the phone, so it must not sound like the photo itself will go.
String? viewerExpiryLabel(DateTime? expiresAt, {DateTime? now}) {
  if (expiresAt == null) return null;
  now ??= DateTime.now();
  final remaining = expiresAt.difference(now);
  if (remaining.isNegative) return null;
  if (remaining.inDays > 7) {
    final local = expiresAt.toLocal();
    final pattern = local.year == now.toLocal().year ? 'd MMM' : 'd MMM y';
    return 'On the server until ${DateFormat(pattern).format(local)}';
  }
  if (remaining.inHours < 24) {
    final hours = remaining.inHours < 1 ? 1 : remaining.inHours;
    return 'On the server for $hours more ${hours == 1 ? 'hour' : 'hours'}';
  }
  final days = remaining.inDays;
  return 'On the server for $days more ${days == 1 ? 'day' : 'days'}';
}

/// Shared geometry for every non-system chat message surface (chat calm
/// §A–§C). `W` is the screen width in dp.
class ChatBubbleGeometry {
  ChatBubbleGeometry._();

  /// A7: the bubble's own side; the far side is what A1/A2 leave.
  static const double nearMargin = 12;

  /// C1 / C2: between bubbles of one run, and before a new run.
  static const double runGap = 2;
  static const double newRunGap = 12;

  /// Inside a run, before a reply's quote.
  static const double quoteGap = 8;

  /// B2: the time line sits this far under a run's last bubble.
  static const double metaGap = 4;

  /// B5: the time line's type, 11/14.
  static const double timestampFontSize = 11;
  static const double timestampLineHeight = 14 / 11;

  /// C4: text bubbles. C5: voice and document bubbles.
  static const EdgeInsets contentPadding = EdgeInsets.symmetric(
    horizontal: 12,
    vertical: 9,
  );
  static const EdgeInsets attachmentPadding = EdgeInsets.all(10);

  /// C6: the leading disc or tile in voice and document bubbles.
  static const double leadingSize = 40;

  /// C9: the group sender disc, and the slot it takes beside the bubble.
  static const double senderDisc = 28;
  static const double senderSlot = nearMargin + senderDisc;

  /// A1: text bubble max width.
  static double textMaxWidth(double w) => math.min(w * 0.78, 420);

  /// A2: photo, video, album, voice, document, link card.
  static double attachmentWidth(double w) =>
      (w * 0.66).clamp(240.0, 340.0).toDouble();

  /// A3: photo and video height for [aspect] = width / height.
  static double mediaHeight(double width, double aspect) =>
      (width / (aspect > 0 ? aspect : 4 / 3))
          .clamp(0.56 * width, 1.25 * width)
          .toDouble();

  /// A5: album tile height.
  static double albumTileHeight(double width) => 0.72 * width;

  /// The height of the time line with its gap: what a run's last bubble gives
  /// up when another one joins below it.
  static double metaHeight(BuildContext context) =>
      metaGap +
      MediaQuery.textScalerOf(context).scale(timestampFontSize) *
          timestampLineHeight;

  static double maxWidth(BuildContext context) =>
      textMaxWidth(MediaQuery.sizeOf(context).width);

  static double attachmentWidthOf(BuildContext context) =>
      attachmentWidth(MediaQuery.sizeOf(context).width);

  static EdgeInsets margin({required bool isMine}) => EdgeInsets.only(
    left: isMine ? 0 : nearMargin,
    right: isMine ? nearMargin : 0,
  );

  /// B1: radius 18; on the sender's side the bottom corner is always 6 and
  /// the top is 6 unless the bubble starts a run. Far side always 18.
  static BorderRadius radius({required bool isMine, required bool runStart}) {
    const tail = Radius.circular(WarmPopTokens.radiusBubbleTail);
    const full = Radius.circular(WarmPopTokens.radiusBubble);
    final top = runStart ? full : tail;
    return BorderRadius.only(
      topLeft: isMine ? full : top,
      topRight: isMine ? top : full,
      bottomLeft: isMine ? full : tail,
      bottomRight: isMine ? tail : full,
    );
  }
}

/// The single outer frame used by text, media, voice, and documents. It
/// holds only content: the time lives on the line under the run (B2). In a
/// chat that hides its messages ([ChatLookScope]) it covers that content, so
/// every kind of bubble is hidden without knowing about it.
class ChatBubbleFrame extends StatelessWidget {
  /// Motion C1: the [MetaData] tag on the bubble's own box.
  static const box = #chatBubbleBox;

  /// Your own bubble's fill: the chat's colour.
  static Color ownFill(BuildContext context) =>
      ChatLookScope.maybeOf(context)?.look.colour.of(context) ??
      context.t.bubbleMine;

  /// Small grey text in a bubble. On the dark own fills the usual one has
  /// under 4.5:1.
  static Color softInk(BuildContext context, {required bool isMine}) =>
      isMine && Theme.of(context).brightness == Brightness.dark
      ? WarmPopTokens.inkSoftOwnDark
      : context.t.inkSoft;

  const ChatBubbleFrame({
    super.key,
    required this.isMine,
    this.runStart = true,
    required this.child,
    this.chrome = true,
    this.padding = ChatBubbleGeometry.contentPadding,
    this.width,
    this.background,
    this.border,
  });

  final bool isMine;
  final bool runStart;
  final Widget child;
  final bool chrome;
  final EdgeInsets? padding;

  /// A fixed width (A2 attachments); null = shrink-wrap up to A1.
  final double? width;
  final Color? background;

  /// Null = the default: a 1 dp line on their bubble in light mode (D-5).
  final Border? border;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final bubbleRadius = ChatBubbleGeometry.radius(
      isMine: isMine,
      runStart: runStart,
    );
    final media = chrome && padding == EdgeInsets.zero;
    Widget content = HiddenContent(
      as: !chrome
          ? HiddenAs.patch
          : media
          ? HiddenAs.block
          : width != null
          ? HiddenAs.file
          : HiddenAs.bars,
      child: child,
    );
    if (padding != null) content = Padding(padding: padding!, child: content);
    if (width != null) content = SizedBox(width: width, child: content);
    if (chrome) {
      content = ClipRRect(borderRadius: bubbleRadius, child: content);
    }
    final light = Theme.of(context).brightness == Brightness.light;

    return Align(
      alignment: isMine ? Alignment.centerRight : Alignment.centerLeft,
      child: Padding(
        padding: ChatBubbleGeometry.margin(isMine: isMine),
        // Motion C1: marks the bubble's own box for the send flight.
        child: MetaData(
          metaData: ChatBubbleFrame.box,
          child: Container(
            constraints: BoxConstraints(
              maxWidth: math.max(
                ChatBubbleGeometry.maxWidth(context),
                width ?? 0,
              ),
            ),
            foregroundDecoration: chrome
                ? BoxDecoration(
                    border: media && ChatLookScope.hides(context)
                        ? Border.all(color: t.line)
                        : border ??
                              (!isMine && light
                                  ? Border.all(color: t.line)
                                  : null),
                    borderRadius: bubbleRadius,
                  )
                : null,
            decoration: chrome
                ? BoxDecoration(
                    color: background ?? (isMine ? ownFill(context) : t.surface),
                    borderRadius: bubbleRadius,
                  )
                : null,
            child: content,
          ),
        ),
      ),
    );
  }
}

/// B2/B4: the quiet line under a run's last bubble: time, ticks on own
/// runs, a star when starred. 11/14 inkSoft; a failed send shows its ⚠ tick.
class ChatBubbleTimestamp extends StatelessWidget {
  const ChatBubbleTimestamp({
    super.key,
    required this.isMine,
    this.createdAt,
    this.status,
    this.starred = false,
  });

  final bool isMine;
  final DateTime? createdAt;
  final String? status;
  final bool starred;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return ExcludeSemantics(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (starred) ...[
            Icon(AppIcons.starOn, size: 12, color: t.inkSoft),
            const SizedBox(width: 2),
          ],
          if (createdAt != null)
            Text(
              DateFormat('HH:mm').format(createdAt!.toLocal()),
              style: TextStyle(
                fontSize: ChatBubbleGeometry.timestampFontSize,
                height: ChatBubbleGeometry.timestampLineHeight,
                color: t.inkSoft,
              ),
            ),
          if (isMine && status != null) ...[
            if (createdAt != null) const SizedBox(width: 3),
            DeliveryTick(status: status!, size: 13),
          ],
        ],
      ),
    );
  }
}

/// The dark pill media overlays put their small white labels on (the time
/// pill, an album's count pill).
class MediaOverlayPill extends StatelessWidget {
  const MediaOverlayPill({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: 0.55),
      borderRadius: BorderRadius.circular(10),
    ),
    child: IconTheme.merge(
      data: const IconThemeData(color: Colors.white),
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: Colors.white),
        child: child,
      ),
    ),
  );
}

/// Centre disc on a media bubble: play, or the upload's ✕. A file that is not
/// on the phone gets a `MediaDownloadPill` instead.
class MediaDisc extends StatelessWidget {
  const MediaDisc({
    super.key,
    required this.icon,
    this.background,
    this.foreground,
    this.iconSize = 26,
  });

  final IconData icon;
  final Color? background;
  final Color? foreground;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: background ?? Colors.black.withValues(alpha: 0.5),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: foreground ?? Colors.white, size: iconSize),
      ),
    );
  }
}
