import 'package:flutter/material.dart';

import '../../core/theme/app_type.dart';
import '../../core/theme/tokens.dart';
import '../../core/utils/app_haptic.dart';
import '../../domain/entities/message.dart';
import '../chat/widgets/expiry_badge.dart';
import 'stickers.dart';

/// Size of a sticker in the chat (§J2.5, decision 3).
const double kStickerChatSize = 128;

/// A sticker picture decoded at its shown size (J2.5.2), never 384² per copy.
class StickerImage extends StatelessWidget {
  const StickerImage(this.sticker, {super.key, required this.size});

  final Sticker sticker;
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    sticker.asset,
    width: size,
    height: size,
    cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
    filterQuality: FilterQuality.medium,
    excludeFromSemantics: true,
  );
}

/// Motion C1: decodes every sticker at chat size, so a sent sticker paints
/// on its row's first frame and its flight from the composer has pixels.
void precacheChatStickers(BuildContext context) {
  final px = (kStickerChatSize * MediaQuery.devicePixelRatioOf(context))
      .round();
  for (final s in kStickers) {
    precacheImage(
      ResizeImage.resizeIfNeeded(px, null, AssetImage(s.asset)),
      context,
    );
  }
}

/// The thumbnail for a sticker message in the reply quote, pinned banner and
/// starred list; nothing for an unknown id or an undecrypted body.
Widget stickerThumb(String? body, double size) {
  final sticker = body == null ? null : stickerById(stickerIdOf(body) ?? '');
  if (sticker == null) return const SizedBox.shrink();
  return ExcludeSemantics(child: StickerImage(sticker, size: size));
}

/// "Sticker, Hi" (J2.5.1); "Sticker" for an unknown id.
String stickerSemanticsLabel(String body) {
  final sticker = stickerById(stickerIdOf(body) ?? '');
  return sticker == null ? 'Sticker' : 'Sticker, ${sticker.label}';
}

/// The chat bubble of a `sticker` message: the image with no bubble fill
/// (§J2.5). Its time is on the line under the run (chat calm B2). [body] is
/// null while decrypting.
class StickerBubble extends StatelessWidget {
  const StickerBubble({
    super.key,
    required this.message,
    required this.body,
    required this.isMine,
    this.runStart = true,
  });

  final Message message;
  final String? body;
  final bool isMine;
  final bool runStart;

  @override
  Widget build(BuildContext context) {
    final body = this.body;
    final sticker = body == null ? null : stickerById(stickerIdOf(body) ?? '');
    final Widget picture;
    if (body == null) {
      picture = const SizedBox.square(dimension: kStickerChatSize);
    } else if (sticker == null) {
      return _UnknownStickerBubble(isMine: isMine, runStart: runStart);
    } else {
      picture = StickerImage(sticker, size: kStickerChatSize);
    }
    return ChatBubbleFrame(
      isMine: isMine,
      chrome: false,
      padding: EdgeInsets.zero,
      child: picture,
    );
  }
}

/// J2.2: a sticker this app does not have (sent by a newer app).
class _UnknownStickerBubble extends StatelessWidget {
  const _UnknownStickerBubble({required this.isMine, required this.runStart});

  final bool isMine;
  final bool runStart;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return ChatBubbleFrame(
      isMine: isMine,
      runStart: runStart,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Sticker', style: TextStyle(fontSize: AppType.subheadline, color: t.ink)),
            Text(
              'Update Kuch Bhi to see it',
              style: TextStyle(
                fontSize: AppType.footnote,
                color: ChatBubbleFrame.softInk(context, isMine: isMine),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// W4 follow-up (user 2026-11-23): the sticker picker is a panel in the
/// keyboard's place, not a sheet. Its height is fixed by the caller, the
/// grid scrolls inside it, and a tab row along the bottom appears once there
/// are two or more [packs], so switching packs never changes its size. It
/// stays open after a send, like a keyboard.
class StickerPanel extends StatefulWidget {
  const StickerPanel({
    super.key,
    required this.onSend,
    this.packs = kStickerPacks,
  });

  final void Function(Sticker sticker) onSend;
  final List<StickerPack> packs;

  @override
  State<StickerPanel> createState() => _StickerPanelState();
}

class _StickerPanelState extends State<StickerPanel> {
  int _pack = 0;
  DateTime _lastSend = DateTime.fromMillisecondsSinceEpoch(0);

  void _send(Sticker s) {
    // J3.2: one sticker per tap, even from a fast double tap.
    final now = DateTime.now();
    if (now.difference(_lastSend) < const Duration(milliseconds: 400)) return;
    _lastSend = now;
    appHaptic(HapticsType.light);
    widget.onSend(s);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final packs = widget.packs;
    final pack = packs[_pack.clamp(0, packs.length - 1)];
    return ColoredBox(
      key: const ValueKey('sticker-panel'),
      color: t.surface,
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            Expanded(
              child: Semantics(
                label: 'Stickers',
                explicitChildNodes: true,
                child: GridView.count(
                  key: PageStorageKey('sticker-grid-${pack.id}'),
                  crossAxisCount: 4,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  padding: const EdgeInsets.all(12),
                  children: [
                    for (final s in pack.stickers)
                      Semantics(
                        button: true,
                        label: 'Send sticker: ${s.label}',
                        child: InkWell(
                          key: ValueKey('sticker-tile-${s.id}'),
                          borderRadius:
                              BorderRadius.circular(WarmPopTokens.radiusSm),
                          onTap: () => _send(s),
                          child: Padding(
                            padding: const EdgeInsets.all(4),
                            child: LayoutBuilder(
                              builder: (context, c) => StickerImage(
                                s,
                                size: c.biggest.shortestSide,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (packs.length > 1)
              DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: t.line)),
                ),
                child: SizedBox(
                  height: 52,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    children: [
                      for (var i = 0; i < packs.length; i++)
                        Semantics(
                          selected: i == _pack,
                          child: IconButton(
                            key: ValueKey('sticker-pack-${packs[i].id}'),
                            tooltip: packs[i].label,
                            isSelected: i == _pack,
                            onPressed: () => setState(() => _pack = i),
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  i == _pack ? t.surface2 : Colors.transparent,
                            ),
                            icon: StickerImage(packs[i].cover, size: 28),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
