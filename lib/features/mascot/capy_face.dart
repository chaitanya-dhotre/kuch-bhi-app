import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_type.dart';
import '../../core/theme/tokens.dart';
import 'capy_look.dart';
import 'chat_capy_pictures.dart';
import 'chat_capy_state.dart';

/// The capybara's head, in the look of the day: on its button in a chat, in
/// Home's offline banner and where a message wasn't sent. Fills its parent.
class CapyFace extends ConsumerStatefulWidget {
  const CapyFace(this.face, {super.key, this.moves = true});

  final ChatCapyFace face;

  /// A new face fades in.
  final bool moves;

  @override
  ConsumerState<CapyFace> createState() => _CapyFaceState();
}

class _CapyFaceState extends ConsumerState<CapyFace> {
  Map<ChatCapyFace, ui.Image>? _pictures;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: CapyLook.current,
    builder: (context, look, _) => Consumer(
      builder: (context, ref, _) {
        // A new look's pictures take a moment; the old ones stay until then.
        final pictures = _pictures =
            ref.watch(chatCapyPicturesProvider(look)).valueOrNull ?? _pictures;
        return AnimatedSwitcher(
          duration: widget.moves ? WarmPopTokens.motionFast : Duration.zero,
          // The old face stays whole under the new one, so it never looks
          // through in between.
          switchOutCurve: const Interval(0, .5),
          layoutBuilder: (current, previous) =>
              Stack(fit: StackFit.expand, children: [...previous, ?current]),
          child: RawImage(
            key: ValueKey((widget.face, look, pictures == null)),
            image: pictures?[widget.face],
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
          ),
        );
      },
    ),
  );
}

/// The number or the "!" at a [CapyFace]'s corner.
class CapySign extends StatelessWidget {
  const CapySign(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final bad = text == '!';
    return Container(
      constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bad ? t.error : t.accent,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusPill),
        border: Border.all(color: t.bg, width: 2),
      ),
      child: Text(
        text,
        textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.3),
        style: TextStyle(
          fontSize: AppType.caption1,
          height: 1,
          fontWeight: FontWeight.w700,
          color: bad ? WarmPopTokens.surface : t.onAccent,
        ),
      ),
    );
  }
}
