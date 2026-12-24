import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../core/theme/tokens.dart';
import '../providers/chat_look_provider.dart';

/// How the chat around it looks (docs/design/pages/chat-capybara.md): times on
/// every message, the colour of your own bubbles, messages hidden. Outside a
/// chat there is none, and everything looks as usual.
class ChatLookScope extends InheritedWidget {
  const ChatLookScope({
    super.key,
    required this.look,
    this.reading = false,
    this.toggleReading,
    required super.child,
  });

  final ChatLook look;

  /// The chat hides its messages, but this one is held ([HoldToRead]).
  final bool reading;

  /// TalkBack's way to show and hide one message; null where nothing hides.
  final VoidCallback? toggleReading;

  static ChatLookScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ChatLookScope>();

  /// Whether what a message says must not be seen here.
  static bool hides(BuildContext context) {
    final scope = maybeOf(context);
    return scope != null && scope.look.hidden && !scope.reading;
  }

  @override
  bool updateShouldNotify(ChatLookScope old) =>
      look != old.look ||
      reading != old.reading ||
      (toggleReading == null) != (old.toggleReading == null);
}

/// While its chat hides messages, one message can be read for as long as a
/// finger holds it. This takes the place of its long-press menu.
class HoldToRead extends StatefulWidget {
  const HoldToRead({super.key, required this.child});

  final Widget child;

  @override
  State<HoldToRead> createState() => _HoldToReadState();
}

class _HoldToReadState extends State<HoldToRead> {
  bool _held = false;

  /// By TalkBack, which has no holding: until it is hidden again.
  bool _shown = false;

  void _hold(bool on) {
    if (_held != on) setState(() => _held = on);
  }

  @override
  Widget build(BuildContext context) {
    final scope = ChatLookScope.maybeOf(context);
    final hidden = scope?.look.hidden ?? false;
    if (!hidden) _held = _shown = false;
    final child = GestureDetector(
      onLongPressStart: hidden ? (_) => _hold(true) : null,
      onLongPressEnd: hidden ? (_) => _hold(false) : null,
      onLongPressCancel: hidden ? () => _hold(false) : null,
      child: widget.child,
    );
    if (scope == null) return child;
    return ChatLookScope(
      look: scope.look,
      reading: _held || _shown,
      toggleReading: hidden ? () => setState(() => _shown = !_shown) : null,
      child: child,
    );
  }
}

/// What stands in for hidden content.
enum HiddenAs {
  /// A bar for each line of words.
  bars,

  /// One plain block: a photo, a video, an album.
  block,

  /// The same with round corners: a sticker or emoji without a bubble.
  patch,

  /// A tile and a bar: a voice message or a file.
  file,
}

/// Keeps the exact size of [child] and draws bars or a block in its place, so
/// nothing in the chat moves. The child isn't drawn, isn't read out and can't
/// be tapped. It stays in the tree, so showing it again is instant.
class HiddenContent extends StatelessWidget {
  const HiddenContent({super.key, required this.as, required this.child});

  final HiddenAs as;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return RawHiddenContent(
      hides: ChatLookScope.hides(context),
      as: as,
      bar: t.ink.withValues(alpha: dark ? .24 : .20),
      block: t.surface2,
      line: t.line,
      child: child,
    );
  }
}

/// [HiddenContent] with its colours worked out.
class RawHiddenContent extends SingleChildRenderObjectWidget {
  const RawHiddenContent({
    super.key,
    required this.hides,
    required this.as,
    required this.bar,
    required this.block,
    required this.line,
    required super.child,
  });

  final bool hides;
  final HiddenAs as;
  final Color bar, block, line;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderHidden(this);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as RenderHidden).look = this;
}

/// Public for the test that looks for words left uncovered.
class RenderHidden extends RenderProxyBox {
  RenderHidden(this._look);

  RawHiddenContent _look;
  set look(RawHiddenContent value) {
    final toggled = value.hides != _look.hides;
    _look = value;
    markNeedsPaint();
    if (toggled) markNeedsSemanticsUpdate();
  }

  bool get hides => _look.hides;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!hides) return super.hitTest(result, position: position);
    if (!size.contains(position)) return false;
    result.add(BoxHitTestEntry(this, position));
    return true;
  }

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (!hides) super.visitChildrenForSemantics(visitor);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!hides) return super.paint(context, offset);
    final canvas = context.canvas;
    final all = offset & size;
    final bar = Paint()..color = _look.bar;
    switch (_look.as) {
      case HiddenAs.bars:
        for (final line in _lines()) {
          final h = line.height * .56;
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(line.left, line.top + line.height * .24, line.width, h)
                  .shift(offset),
              Radius.circular(h / 2),
            ),
            bar,
          );
        }
      case HiddenAs.block:
        canvas.drawRect(all, Paint()..color = _look.block);
      case HiddenAs.patch:
        final shape = RRect.fromRectAndRadius(
          all.deflate(.5),
          const Radius.circular(WarmPopTokens.radiusBubble),
        );
        canvas
          ..drawRRect(shape, Paint()..color = _look.block)
          ..drawRRect(
            shape,
            Paint()
              ..color = _look.line
              ..style = PaintingStyle.stroke,
          );
      case HiddenAs.file:
        const tile = 40.0;
        canvas
          ..drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromCenter(
                center: all.centerLeft + const Offset(tile / 2, 0),
                width: tile,
                height: tile,
              ),
              const Radius.circular(WarmPopTokens.radiusSm),
            ),
            bar,
          )
          ..drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(
                all.left + tile + 10,
                all.center.dy - 6,
                (all.width - tile - 10) * .6,
                12,
              ),
              const Radius.circular(6),
            ),
            bar,
          );
    }
  }

  /// Each line of every text inside, as wide as its words.
  List<Rect> _lines() {
    final lines = <Rect>[];
    void visit(RenderObject node) {
      if (node is! RenderParagraph) return node.visitChildren(visit);
      final toMe = node.getTransformTo(this);
      Rect? line;
      for (final box in node.getBoxesForSelection(
        TextSelection(
          baseOffset: 0,
          extentOffset: node.text.toPlainText().length,
        ),
      )) {
        final rect = box.toRect();
        if (line != null && rect.center.dy < line.bottom && rect.center.dy > line.top) {
          line = line.expandToInclude(rect);
          continue;
        }
        if (line != null) lines.add(MatrixUtils.transformRect(toMe, line));
        line = rect;
      }
      if (line != null) lines.add(MatrixUtils.transformRect(toMe, line));
    }

    visitChildren(visit);
    return lines;
  }
}
