import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

enum _Part { text, icons }

/// The inside of the message field: the typed text over the whole width, and
/// the icons in the bottom right corner, which never move. When the last line
/// would reach the icons they get a line of their own (floating layout, F1).
///
/// [text] is a [TextField] on [controller] with no side padding of its own.
class TextOverIcons
    extends SlottedMultiChildRenderObjectWidget<_Part, RenderBox> {
  const TextOverIcons({
    super.key,
    required this.controller,
    required this.text,
    required this.icons,
  });

  final TextEditingController controller;
  final Widget text;
  final Widget icons;

  @override
  Iterable<_Part> get slots => _Part.values;

  @override
  Widget childForSlot(_Part slot) => switch (slot) {
    _Part.text => text,
    _Part.icons => icons,
  };

  @override
  SlottedContainerRenderObjectMixin<_Part, RenderBox> createRenderObject(
    BuildContext context,
  ) => _RenderTextOverIcons(controller);

  @override
  void updateRenderObject(BuildContext context, RenderObject box) =>
      (box as _RenderTextOverIcons).controller = controller;
}

class _RenderTextOverIcons extends RenderBox
    with SlottedContainerRenderObjectMixin<_Part, RenderBox> {
  _RenderTextOverIcons(this._controller);

  // A letter that doesn't change the field's size reaches no layout above the
  // field, but it can bring the last line to the icons.
  TextEditingController _controller;
  set controller(TextEditingController value) {
    if (value == _controller) return;
    if (attached) {
      _controller.removeListener(markNeedsLayout);
      value.addListener(markNeedsLayout);
    }
    _controller = value;
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.addListener(markNeedsLayout);
  }

  @override
  void detach() {
    _controller.removeListener(markNeedsLayout);
    super.detach();
  }

  static const _side = 16.0;

  /// The icons' own line is at least this tall, or small text would touch them.
  static const _iconLine = 24.0;

  RenderBox get _text => childForSlot(_Part.text)!;
  RenderBox get _icons => childForSlot(_Part.icons)!;

  static Offset _at(RenderBox child) =>
      (child.parentData! as BoxParentData).offset;

  static RenderEditable? _editableIn(RenderObject box) {
    if (box is RenderEditable) return box;
    RenderEditable? found;
    box.visitChildren((child) => found ??= _editableIn(child));
    return found;
  }

  @override
  void performLayout() {
    final icons = _icons..layout(constraints.loosen(), parentUsesSize: true);
    final width = constraints.maxWidth;
    // Nothing typed yet: the hint stays clear of the icons.
    final empty = _controller.text.isEmpty;
    final beside = width - icons.size.width - _side;
    final text = _text
      ..layout(
        BoxConstraints.tightFor(
          width: math.max(0, empty ? beside : width - 2 * _side),
        ),
        parentUsesSize: true,
      );

    // Room under the text. With more than one line the short last one keeps
    // what [_iconLine] adds, so the field never shrinks when a line wraps.
    var below = 0.0;
    final typed = _editableIn(text);
    if (typed != null && !empty) {
      final line = typed.preferredLineHeight;
      final iconLine = math.max(line, _iconLine);
      final end = _lastLine(typed);
      // While it scrolls any line can be the one beside the icons.
      final scrolls = end.bottom > line * (typed.maxLines ?? 1) + 1;
      if (scrolls || end.right > beside - 4) {
        below = iconLine;
      } else if (end.bottom > line * 1.5) {
        below = iconLine - line;
      }
    }

    final wanted = text.size.height + below;
    size = constraints.constrain(
      Size(width, math.max(wanted, icons.size.height)),
    );
    (text.parentData! as BoxParentData).offset = Offset(
      _side,
      math.max(0, (size.height - wanted) / 2),
    );
    (icons.parentData! as BoxParentData).offset = Offset(
      width - icons.size.width,
      size.height - icons.size.height,
    );
  }

  /// Where the last line ends: its right edge, whichever way it is written,
  /// and its bottom in the whole text. Both come from the text as it is now,
  /// even when the field itself is laid out after this box.
  static ({double right, double bottom}) _lastLine(RenderEditable typed) {
    final length = typed.text?.toPlainText().length ?? 0;
    final caret = typed
        .getEndpointsForSelection(TextSelection.collapsed(offset: length))
        .last
        .point;
    final middle = caret.dy - typed.preferredLineHeight / 2;
    var right = caret.dx;
    for (final box in typed.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: length),
    )) {
      if (box.bottom > middle) right = math.max(right, box.right);
    }
    return (right: right, bottom: caret.dy + typed.offset.pixels);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    context
      ..paintChild(_text, offset + _at(_text))
      ..paintChild(_icons, offset + _at(_icons));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    bool hit(RenderBox child, Offset Function(Offset) inside) =>
        result.addWithPaintOffset(
          offset: _at(child),
          position: position,
          hitTest: (result, p) => child.hitTest(result, position: inside(p)),
        );
    if (hit(_icons, (p) => p)) return true;
    // Beside and below the text is still the field.
    final text = _text.size;
    return hit(
      _text,
      (p) => Offset(
        p.dx.clamp(0, math.max(0, text.width - .1)),
        p.dy.clamp(0, math.max(0, text.height - .1)),
      ),
    );
  }
}
