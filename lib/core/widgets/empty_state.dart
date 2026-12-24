import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../features/mascot/capy.dart';
import '../../features/mascot/capy_speech.dart';
import '../theme/app_type.dart';
import '../theme/tokens.dart';
import 'floating.dart';

/// Registry R7: nothing here, nothing found, or it didn't load. One picture
/// size, a title, one sentence and at most one button, never inside message
/// bubbles.
///
/// On a page it always starts at the same height of the SCREEN (round 2 C2):
/// an app bar, a banner or the keyboard changes the room around it, not where
/// it sits. Only when the room gets too small does it move up, then scroll.
/// In a sheet or dialog it just takes the height it needs.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.title,
    this.subtitle,
    this.action,
    this.withMascot = true,
    this.act = CapyAct.sit,
    this.hops = 0,
    this.speaks = false,
  });

  final String title;
  final String? subtitle;
  final Widget? action;
  final bool withMascot;

  /// The picture: [CapyAct.sit] for nothing yet, [CapyAct.rest] for nothing
  /// found, [CapyAct.worried] for couldn't load.
  final CapyAct act;

  /// See [Capy.hops].
  final int hops;

  /// The capybara says the title itself, in a bubble above it.
  final bool speaks;

  /// The top of the picture, as a part of the screen's height: the whole
  /// block then sits about a third of the way down.
  static const double top = .22;

  static const double _pad = 16;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    // Large text on a low screen: the words and the button come first.
    final cramped =
        MediaQuery.sizeOf(context).height < 700 &&
        MediaQuery.textScalerOf(context).scale(1) > 1.3;
    final picture = withMascot && !cramped;
    final bubble = _Height();
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32, vertical: _pad),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (picture && speaks)
            _Measured(
              into: bubble,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: CapySpeech(title),
              ),
            ),
          if (picture) ...[
            Capy(act, hops: hops),
            SizedBox(height: speaks ? 12 : 16),
          ],
          if (!picture || !speaks)
            Text(
              title,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppType.body,
                height: 22 / AppType.body,
                fontWeight: FontWeight.w600,
                color: t.ink,
              ),
            ),
          if (subtitle != null) ...[
            if (!picture || !speaks) const SizedBox(height: 4),
            Text(
              subtitle!,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: AppType.subheadline,
                height: 20 / AppType.subheadline,
                color: t.inkSoft,
              ),
            ),
          ],
          if (action != null) ...[const SizedBox(height: 20), action!],
        ],
      ),
    );
    final page = Scaffold.maybeOf(context);
    if (page == null) return Center(heightFactor: 1, child: content);
    return LayoutBuilder(
      builder: (context, box) {
        // Under a floating row: never behind it, however low the room.
        final top = box.hasBoundedHeight
            ? MediaQuery.paddingOf(context).top
            : 0.0;
        final anchored = _ScreenAnchor(
          page: () => page.mounted
              ? page.context.findRenderObject() as RenderBox?
              : null,
          room: box.hasBoundedHeight
              ? math.max(0, box.maxHeight - top)
              : box.minHeight,
          above: bubble,
          child: content,
        );
        return box.hasBoundedHeight
            ? SingleChildScrollView(
                padding: EdgeInsets.only(top: top),
                child: anchored,
              )
            : anchored;
      },
    );
  }
}

/// An [EmptyState] on a page that can be pulled to refresh. [header] scrolls
/// with it, and starts with a [TopRoom]; [bottom] is the room something floating takes at the end.
class EmptyPage extends StatefulWidget {
  const EmptyPage({
    super.key,
    this.header,
    required this.child,
    this.controller,
    this.bottom = 0,
  });

  final Widget? header;
  final EmptyState child;
  final ScrollController? controller;
  final double bottom;

  @override
  State<EmptyPage> createState() => _EmptyPageState();
}

class _EmptyPageState extends State<EmptyPage> {
  double _above = 0;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => ListView(
      controller: widget.controller,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: widget.bottom),
      children: [
        MeasureHeight(
          onHeight: (height) => setState(() => _above = height),
          child: widget.header ?? const TopRoom(),
        ),
        ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: math.max(0, box.maxHeight - widget.bottom - _above),
          ),
          child: widget.child,
        ),
      ],
    ),
  );
}

/// A height that layout writes and paint reads, in the same frame.
class _Height {
  double value = 0;
}

class _Measured extends SingleChildRenderObjectWidget {
  const _Measured({required this.into, required super.child});

  final _Height into;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMeasured(into);

  @override
  void updateRenderObject(BuildContext context, _RenderMeasured renderObject) =>
      renderObject.into = into;
}

class _RenderMeasured extends RenderProxyBox {
  _RenderMeasured(this._into);

  _Height _into;
  set into(_Height value) {
    _into = value;
    if (hasSize) value.value = size.height;
  }

  @override
  void performLayout() {
    super.performLayout();
    _into.value = size.height;
  }
}

/// Fills [room] and draws its child at [EmptyState.top] of the page, higher by
/// what [above] the picture takes, so the picture is at one height everywhere.
class _ScreenAnchor extends SingleChildRenderObjectWidget {
  const _ScreenAnchor({
    required this.page,
    required this.room,
    required this.above,
    required super.child,
  });

  final RenderBox? Function() page;
  final double room;
  final _Height above;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderScreenAnchor(page, room, above);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderScreenAnchor renderObject,
  ) {
    renderObject
      ..page = page
      ..room = room
      ..above = above;
  }
}

class _RenderScreenAnchor extends RenderShiftedBox {
  _RenderScreenAnchor(this.page, this._room, this.above) : super(null);

  RenderBox? Function() page;
  _Height above;

  double _room;
  set room(double value) {
    if (value == _room) return;
    _room = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    child!.layout(
      BoxConstraints.tightFor(width: constraints.maxWidth),
      parentUsesSize: true,
    );
    size = constraints.constrain(
      Size(constraints.maxWidth, math.max(_room, child!.size.height)),
    );
    (child!.parentData! as BoxParentData).offset = Offset.zero;
  }

  /// Where this box sits on the page is only known once every parent is laid
  /// out, so the child's place is settled here. Taps and the screen reader
  /// use the same offset. A banner or the keyboard changes this box's height,
  /// which always brings it back here.
  @override
  void paint(PaintingContext context, Offset offset) {
    final screen = page();
    if (screen != null && screen.attached && screen.hasSize) {
      final start = localToGlobal(Offset.zero, ancestor: screen).dy;
      final free = math.max(0.0, size.height - child!.size.height);
      (child!.parentData! as BoxParentData).offset = Offset(
        0,
        (screen.size.height * EmptyState.top -
                EmptyState._pad -
                start -
                above.value)
            .clamp(0.0, free)
            .roundToDouble(),
      );
    }
    super.paint(context, offset);
  }
}
