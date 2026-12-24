import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../media/providers/media_viewer_providers.dart';
import '../message_offline_policy.dart';
import '../providers/chat_provider.dart';
import 'why_sheet.dart';

/// One hero-tag namespace for a message's media (audit §3.10): the bubble's
/// thumbnail and its fullscreen viewer must agree on the tag, so both wrap it
/// in this helper.
String mediaHeroTag(String serverId) => 'media_$serverId';

/// The placeholder for a photo, video or document whose load came back
/// empty. mediaFileProvider keeps that result, so the tap drops it and the
/// bubble fetches again. Offline the tap waits for the network (38% + hint);
/// the provider re-runs by itself on reconnect. A blob the store marked
/// failed (expired, dead link, can't be opened) is final: no retry is offered,
/// and a tap says why ([MediaEndedNote]).
class MediaRetry extends ConsumerWidget {
  const MediaRetry({
    super.key,
    required this.media,
    required this.what,
    required this.icon,
    this.ink,
    this.inline = false,
    this.explain = true,
  });

  final MediaRef media;

  /// "Photo", "Video", "Document": the start of the spoken label.
  final String what;
  final IconData icon;

  /// Caption colour; defaults to the soft ink of a surface placeholder.
  final Color? ink;

  /// Passed on to [MediaEndedNote].
  final bool inline;
  final bool explain;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(mediaBlobStatusProvider(media)).valueOrNull;
    switch (status) {
      case MediaBlobStatus.expired || MediaBlobStatus.deadLink:
        return MediaEndedNote.gone(
          what,
          inline: inline,
          explain: explain,
          ink: ink,
        );
      case MediaBlobStatus.cantDecrypt || MediaBlobStatus.failedCheck:
        return MediaEndedNote.locked(
          what,
          failedCheck: status == MediaBlobStatus.failedCheck,
          inline: inline,
          explain: explain,
          ink: ink,
        );
      case MediaBlobStatus.other || null:
    }
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final caption = online ? 'Tap to retry' : kOfflineActionHint;
    final color = ink ?? context.t.inkSoft;
    return Semantics(
      button: true,
      enabled: online,
      label: "$what didn't load. $caption",
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: online
            ? () {
                ref.invalidate(mediaBlobStatusProvider(media));
                ref.invalidate(mediaFileProvider(media));
              }
            : null,
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: ExcludeSemantics(
            child: Padding(
              padding: const EdgeInsets.all(8),
              // A fixed-height photo slot at 200% text: shrink, never clip.
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Opacity(
                      opacity: online ? 1 : .38,
                      child: Icon(icon, color: color),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      caption,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: color, fontSize: AppType.caption1),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
