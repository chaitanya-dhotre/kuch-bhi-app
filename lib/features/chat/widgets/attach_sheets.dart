import 'package:flutter/material.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/constants/app_strings.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/menu_card.dart';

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
  final reduce = MediaQuery.disableAnimationsOf(context);
  return Navigator.of(context).push<String>(
    _AnchoredMenuRoute<String>(
      openDuration: reduce
          ? WarmPopTokens.motionFast
          : WarmPopTokens.motionBase,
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
                  row(Icons.camera_alt_outlined, 'Take a photo', 'camera',
                      first: true),
                  row(Icons.videocam_outlined, 'Record a video',
                      'video_camera'),
                  row(Icons.photo_library_outlined, 'Photos and videos',
                      'gallery'),
                  row(Icons.attach_file_outlined, kMediaRowDocumentLabel,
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
  _AnchoredMenuRoute({required this.openDuration, required this.builder});

  final Duration openDuration;
  final Widget Function(BuildContext, Animation<double>) builder;

  @override
  Color? get barrierColor => WarmPopTokens.scrim;

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => 'Close menu';

  @override
  Duration get transitionDuration => openDuration;

  @override
  Duration get reverseTransitionDuration => WarmPopTokens.motionFast;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
          Animation<double> secondaryAnimation) =>
      builder(context, animation);
}

/// Quality: `'normal'`, `'high'`, or `null`. Decision 2: each subtitle says
/// how long the server keeps it (High is kept half as long).
///
/// 12.5 B5: an album asks once. All photos use the photo sheet, all videos
/// the video sheet, and a mixed album uses [mixed] — title **Quality**, with
/// both caps and both retention windows in one subtitle.
Future<String?> showMediaQualitySheet(
  BuildContext context, {
  required bool isVideo,
  bool mixed = false,
}) {
  final String title;
  final String normal;
  final String high;
  if (mixed) {
    title = 'Quality';
    normal =
        'Photos up to ${AppConstants.photoNormalMaxPx}px, videos '
        '${AppConstants.videoNormalQuality} · kept '
        '${AppConstants.retentionPhotoNormalDays} and '
        '${AppConstants.retentionVideoNormalDays} days';
    high =
        'Photos up to ${AppConstants.photoHighMaxPx}px, videos '
        '${AppConstants.videoHighQuality} · kept '
        '${AppConstants.retentionPhotoHighDays} and '
        '${AppConstants.retentionVideoHighDays} days';
  } else if (isVideo) {
    title = 'Video quality';
    normal =
        '${AppConstants.videoNormalQuality} · kept '
        '${AppConstants.retentionVideoNormalDays} days';
    high =
        '${AppConstants.videoHighQuality} · kept '
        '${AppConstants.retentionVideoHighDays} days';
  } else {
    title = 'Photo quality';
    normal =
        '60% quality, up to ${AppConstants.photoNormalMaxPx}px · kept '
        '${AppConstants.retentionPhotoNormalDays} days';
    high =
        '90% quality, up to ${AppConstants.photoHighMaxPx}px · kept '
        '${AppConstants.retentionPhotoHighDays} days';
  }
  return showAppSheet<String>(
    context: context,
    builder: (sheetContext) => AppSheetChrome(
      title: title,
      children: [
        SheetActionRow(
          icon: Icons.compress,
          label: 'Normal',
          subtitle: normal,
          onTap: () => Navigator.of(sheetContext).pop('normal'),
        ),
        SheetActionRow(
          icon: Icons.hd,
          label: 'High',
          subtitle: high,
          onTap: () => Navigator.of(sheetContext).pop('high'),
        ),
      ],
    ),
  );
}
