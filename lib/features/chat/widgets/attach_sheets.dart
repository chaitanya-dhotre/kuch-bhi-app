import 'package:flutter/material.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/format_utils.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/first_line_icon.dart';
import '../../../core/widgets/menu_card.dart';
import '../../../infrastructure/media/media_preparer.dart'
    show MediaTooBig, NoSpaceLeft;
import '../../../services/video_plan.dart';
import '../message_offline_policy.dart';

/// Attach source: `'camera'`, `'video_camera'`, `'gallery'`, `'document'`,
/// or `null` when dismissed.
///
/// 12.5 B1: Photo library and Video library are one **Photos and videos**
/// row (`gallery`), which picks up to 20 photos and videos together.
///
/// W4 follow-up (user 2026-11-23): not a sheet any more but a card that
/// grows above the paperclip, like Home's "+" menu, over the app scrim. The
/// card and [closeButton] (drawn exactly over the paperclip, above the
/// scrim) follow [link], so they ride along while the keyboard drops.
/// Order: the two camera rows together, then the pickers.
Future<String?> showAttachMenu(
  BuildContext context, {
  required LayerLink link,
  required Widget Function(VoidCallback onClose) closeButton,
}) {
  return Navigator.of(context).push<String>(
    _AnchoredMenuRoute<String>(
      still: MediaQuery.disableAnimationsOf(context),
      builder: (routeContext, animation) {
        Widget row(IconData icon, String label, String value,
                {bool first = false}) =>
            SheetActionRow(
              key: ValueKey('attach-$value'),
              autofocus: first,
              icon: icon,
              label: label,
              onTap: () => Navigator.of(routeContext).pop(value),
            );
        return Stack(
          children: [
            CompositedTransformFollower(
              link: link,
              showWhenUnlinked: false,
              targetAnchor: Alignment.topLeft,
              followerAnchor: Alignment.bottomLeft,
              offset: const Offset(0, -12),
              child: MenuCard(
                cardKey: const ValueKey('attach-menu'),
                animation: animation,
                origin: Alignment.bottomLeft,
                children: [
                  row(AppIcons.camera, 'Take a photo', 'camera',
                      first: true),
                  row(AppIcons.video, 'Record a video',
                      'video_camera'),
                  row(AppIcons.photos, 'Photos and videos',
                      'gallery'),
                  row(AppIcons.attach, kMediaRowDocumentLabel,
                      'document'),
                ],
              ),
            ),
            CompositedTransformFollower(
              link: link,
              showWhenUnlinked: false,
              child: closeButton(() => Navigator.of(routeContext).pop()),
            ),
          ],
        );
      },
    ),
  );
}

/// A see-through route over the app scrim: back, a scrim tap and the
/// TalkBack escape close it, and focus returns to what had it.
class _AnchoredMenuRoute<T> extends PopupRoute<T> {
  _AnchoredMenuRoute({required this.still, required this.builder});

  final bool still;
  final Widget Function(BuildContext, Animation<double>) builder;

  @override
  AnimationController createAnimationController() =>
      PopSprings(vsync: navigator!, still: still);

  @override
  Color? get barrierColor => WarmPopTokens.scrim;

  @override
  Curve get barrierCurve => const PopBarrierCurve();

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => 'Close menu';

  /// The spring sets its own time.
  @override
  Duration get transitionDuration => WarmPopTokens.motionFast;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation) =>
      builder(context, animation);
}

String _keptCopy(String kind, int days) =>
    '$kind file. Stays on the server for $days days.';

/// Quality: `'normal'`, `'high'`, or `null`. Decision 2: each subtitle says
/// how long the server keeps it (High is kept half as long).
///
/// 12.5 B5: an album asks once. All photos use the photo sheet, all videos
/// the video sheet, and a mixed album uses [mixed] — title **Quality**, with
/// both retention windows in one subtitle.
///
/// Wave 4: a video too long for a quality is sent smaller, and this says so
/// before it is sent. [longest] = seconds of the longest video; a single one
/// too long for High can't pick it: it would only be kept half as long.
Future<String?> showMediaQualitySheet(
  BuildContext context, {
  required bool isVideo,
  bool mixed = false,
  int longest = 0,
  bool several = false,
  String? note, // what was left out; a toast would sit behind the sheet
}) {
  final String title;
  String normal;
  String high;
  final maxHigh = VideoStep.p1080.longest;
  final maxNormal = VideoStep.p720.longest;
  final noHigh = longest > maxHigh && !several;
  if (mixed) {
    title = 'Quality';
    normal =
        'Smaller files. Photos stay on the server for '
        '${AppConstants.retentionPhotoNormalDays} days, videos for '
        '${AppConstants.retentionVideoNormalDays}.';
    high =
        'Sharper, bigger files. Photos stay on the server for '
        '${AppConstants.retentionPhotoHighDays} days, videos for '
        '${AppConstants.retentionVideoHighDays}.';
  } else if (isVideo) {
    title = 'Video quality';
    normal = _keptCopy('Smaller', AppConstants.retentionVideoNormalDays);
    high = _keptCopy('Sharper, bigger', AppConstants.retentionVideoHighDays);
  } else {
    title = 'Photo quality';
    normal = _keptCopy('Smaller', AppConstants.retentionPhotoNormalDays);
    high = _keptCopy('Sharper, bigger', AppConstants.retentionPhotoHighDays);
  }
  if (noHigh) {
    high = highOnlyUpTo(formatMmSs(maxHigh));
    if (longest > maxNormal) {
      normal =
          'Smaller and less sharp, so a long video fits. Stays on the server '
          'for ${AppConstants.retentionVideoNormalDays} days.';
    }
  } else {
    if (longest > maxHigh) {
      high = '$high ${longVideosLessSharp(formatMmSs(maxHigh))}';
    }
    if (longest > maxNormal) {
      normal = '$normal ${longVideosLessSharp(formatMmSs(maxNormal))}';
    }
  }
  return showAppSheet<String>(
    context: context,
    builder: (sheetContext) => AppSheetChrome(
      title: title,
      children: [
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                FirstLineIcon(
                  lineHeight: 22,
                  child: Icon(
                    AppIcons.error,
                    color: sheetContext.t.error,
                    size: 18,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    note,
                    style: TextStyle(
                      fontSize: AppType.subheadline,
                      height: 22 / AppType.subheadline,
                      color: sheetContext.t.ink,
                    ),
                  ),
                ),
              ],
            ),
          ),
        SheetActionRow(
          icon: AppIcons.smaller,
          label: 'Normal',
          subtitle: normal,
          onTap: () => Navigator.of(sheetContext).pop('normal'),
        ),
        SheetActionRow(
          icon: AppIcons.hd,
          label: 'High',
          subtitle: high,
          enabled: !noHigh,
          onTap: () => Navigator.of(sheetContext).pop('high'),
        ),
      ],
    ),
  );
}

/// "8:10": the longest video that can be sent at all.
String get longestVideo => formatMmSs(VideoStep.p480.longest);

/// Why `sendPicked` sent nothing. [kind]: 'photo', 'video', null = several.
String pickedNotSent(Object error, String? kind) => switch (error) {
  NoSpaceLeft(:final missing) => noSpaceText(missing),
  MediaTooBig() when kind == 'video' => videoTooLong(longestVideo),
  MediaTooBig() => kUploadTooBig,
  _ => "Couldn't send${kind == null ? '' : ' $kind'}. Try again.",
};
