import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../theme/app_type.dart';
import '../theme/tokens.dart';

// The floating layout (docs/design/pages/floating-layout.md): no solid bars.
// The top row floats and stays, the page scrolls away under it.

/// The height of the buttons in the top row, and of a pill at normal text.
const double kFloatingSize = 48;

/// The room between the pieces of the top row.
const double kFloatingGap = 8;

/// What can be tapped in the top row: a round button or a pill, on the same
/// surface as Home's search and "+".
class FloatingSurface extends StatelessWidget {
  const FloatingSurface({
    super.key,
    this.radius = WarmPopTokens.radiusXl,
    required this.child,
  });

  final double radius;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final corners = BorderRadius.circular(radius);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: corners,
        boxShadow: WarmPopTokens.cardShadow(t.shadow),
      ),
      child: Material(
        color: t.surface,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: corners,
          side: BorderSide(color: t.line),
        ),
        child: child,
      ),
    );
  }
}

/// One round button of the top row.
class FloatingButton extends StatelessWidget {
  const FloatingButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => FloatingSurface(
    child: SizedBox.square(
      dimension: kFloatingSize,
      child: IconButton(
        tooltip: tooltip,
        color: context.t.ink,
        icon: Icon(icon),
        onPressed: onPressed,
      ),
    ),
  );
}

/// The way back, in the top row. Without [onPressed] it goes back like the
/// phone's own button, so a page can still say no.
class FloatingBack extends StatelessWidget {
  const FloatingBack({super.key, this.onPressed});

  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => FloatingSurface(
    child: SizedBox.square(
      dimension: kFloatingSize,
      child: BackButton(color: context.t.ink, onPressed: onPressed),
    ),
  );
}

/// The room a page keeps free at its top: the first thing in every list under
/// a [FloatingPage].
class TopRoom extends StatelessWidget {
  const TopRoom({super.key});

  @override
  Widget build(BuildContext context) =>
      SizedBox(height: MediaQuery.paddingOf(context).top);
}

/// The page's colour behind the top row and what hangs under it: solid at the
/// top, gone a little below [child]. Drawn only; taps go through to the page.
class TopFade extends StatelessWidget {
  const TopFade({
    super.key,
    this.scrolled,
    this.length = 56,
    required this.child,
  });

  /// How far the page is scrolled: the fade comes in [over] the first bit, so
  /// a title at rest is never pale. Null = always there.
  final ValueNotifier<double>? scrolled;

  static const over = 24.0;

  /// How much of [child], from its lower edge, the page shows through. The
  /// row's own height keeps the clock on the solid part.
  final double length;

  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _TopFadePainter(context.t.bg, scrolled, length),
    child: child,
  );
}

class _TopFadePainter extends CustomPainter {
  _TopFadePainter(this.color, this.scrolled, this.length)
    : super(repaint: scrolled);

  final Color color;
  final ValueNotifier<double>? scrolled;
  final double length;

  /// How far the fade reaches below the row.
  static const _below = 10.0;

  @override
  void paint(Canvas canvas, Size size) {
    final there = (scrolled?.value ?? TopFade.over) / TopFade.over;
    if (there == 0) return;
    final rect = Offset.zero & Size(size.width, size.height + _below);
    final solid = ((size.height - length) / rect.height).clamp(0.0, 1.0);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            for (final a in const [1.0, 1.0, .8, 0.0])
              color.withValues(alpha: a * there),
          ],
          stops: [0, solid, solid + (1 - solid) * .45, 1],
        ).createShader(rect),
    );
  }

  @override
  bool? hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_TopFadePainter old) =>
      old.color != color || old.scrolled != scrolled || old.length != length;
}

/// The last bit of a list fades out above what floats at the bottom, like under
/// Home's search. Goes in the list's [Stack].
class BottomFade extends StatelessWidget {
  const BottomFade({super.key, this.controller});

  /// Of a list that starts at the bottom (a chat): no fade while its newest
  /// item is showing.
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final bg = context.t.bg;
    final fade = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [bg.withAlpha(0), bg],
          stops: const [0, .9],
        ),
      ),
    );
    return Positioned(
      left: 0,
      right: 0,
      // A pixel further: at an odd screen density the list's last line of
      // pixels showed under it.
      bottom: -1,
      height: 23,
      child: IgnorePointer(
        child: switch (controller) {
          null => fade,
          final list => ListenableBuilder(
            listenable: list,
            builder: (context, child) => AnimatedOpacity(
              opacity:
                  list.hasClients &&
                      list.position.hasContentDimensions &&
                      list.position.extentBefore > 4
                  ? 1
                  : 0,
              duration: motionOf(context, WarmPopTokens.motionFast),
              child: child,
            ),
            child: fade,
          ),
        },
      ),
    );
  }
}

/// Tells [onHeight] how tall its child is, right after the frame in which that
/// changed.
class MeasureHeight extends SingleChildRenderObjectWidget {
  const MeasureHeight({super.key, required this.onHeight, super.child});

  final ValueChanged<double> onHeight;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMeasureHeight(onHeight);

  @override
  void updateRenderObject(BuildContext context, RenderObject box) =>
      (box as _RenderMeasureHeight).onHeight = onHeight;
}

class _RenderMeasureHeight extends RenderProxyBox {
  _RenderMeasureHeight(this.onHeight);

  ValueChanged<double> onHeight;
  double? _told;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    if (height == _told) return;
    _told = height;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (attached) onHeight(height);
    });
  }
}

/// Tabs as one floating pill: the mark (a marked chip on Home) glides and
/// stretches to the next one, also under a swiping finger, and the words never
/// move.
class PillTabs extends StatelessWidget {
  const PillTabs({
    super.key,
    required this.tabs,
    this.controller,
    this.margin = const EdgeInsets.fromLTRB(12, 4, 12, 4),
  });

  final List<String> tabs;

  /// Null: the [DefaultTabController]'s.
  final TabController? controller;
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context) => Padding(
    padding: margin,
    child: FloatingSurface(
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.34,
        child: TabBar(
          controller: controller,
          // The words sit in the middle: no room kept for a line under them.
          indicatorWeight: 0,
          indicator: ShapeDecoration(
            color: context.t.accentSoft,
            shape: StadiumBorder(
              side: BorderSide(color: context.t.accent, width: 1.5),
            ),
          ),
          indicatorPadding: const EdgeInsets.all(4),
          labelPadding: const EdgeInsets.symmetric(horizontal: 10),
          splashBorderRadius: BorderRadius.circular(WarmPopTokens.radiusXl),
          tabs: [
            for (final name in tabs)
              Tab(
                height: kFloatingSize,
                child: FittedBox(fit: BoxFit.scaleDown, child: Text(name)),
              ),
          ],
        ),
      ),
    ),
  );
}

/// The title of a page or a dialog.
TextStyle pageTitleStyle(BuildContext context) => TextStyle(
  fontSize: AppType.title3,
  height: 26 / AppType.title3,
  fontWeight: FontWeight.w700,
  color: context.t.ink,
);

/// A page under a floating top row: back (when there is a way back), the title
/// and [actions] at the end.
///
/// The title is plain text until the page is scrolled. Then it becomes a pill
/// like the name in a chat, and a tap on it goes back to the top. Its words
/// never move. [child] fills the whole page; what is at its top finds the
/// room it has to leave in `MediaQuery.paddingOf(context).top` ([TopRoom]).
class FloatingPage extends StatefulWidget {
  const FloatingPage({
    super.key,
    required this.title,
    this.titleStyle,
    this.titleShown = true,
    this.subtitle,
    this.leading,
    this.actions = const [],
    this.row,
    this.below,
    required this.child,
  });

  final String title;
  final TextStyle? titleStyle;

  /// False where a big name on the page is its title: only the screen reader
  /// says [title], and the page starts between the buttons, a little lower.
  final bool titleShown;

  /// One quiet line under the title, in the same pill.
  final String? subtitle;

  /// Instead of back.
  final Widget? leading;
  final List<Widget> actions;

  /// Takes the place of the whole row for a while (selecting).
  final Widget? row;

  /// Stays under the row: a search field, a notice, or [PillTabs], whose lists
  /// are then the ones the title follows.
  final Widget? below;
  final Widget child;

  @override
  State<FloatingPage> createState() => _FloatingPageState();
}

class _FloatingPageState extends State<FloatingPage> {
  /// The row's usual height, until it is measured.
  late final _room = ValueNotifier<double>(
    MediaQuery.paddingOf(context).top + (widget.titleShown ? 56 : 4 + _lower),
  );

  /// How much lower than the buttons a page without a title starts.
  static const _lower = 12.0;

  final _scrolled = ValueNotifier<double>(0);
  bool _raised = false;

  /// The list that scrolled last, for the way back to its top.
  ScrollPosition? _position;

  bool get _tabs => widget.below is PillTabs;
  int _tab = 0;

  @override
  void dispose() {
    _room.dispose();
    _scrolled.dispose();
    super.dispose();
  }

  void _follow(ScrollMetrics metrics, BuildContext? list) {
    if (metrics.axis != Axis.vertical) return;
    if (list != null) _position = Scrollable.maybeOf(list)?.position;
    // No further than the fade needs, or the row is drawn again for every
    // pixel of a scroll.
    _scrolled.value = metrics.extentBefore.clamp(0, TopFade.over);
    final raised = metrics.extentBefore > 8;
    if (raised != _raised) setState(() => _raised = raised);
  }

  bool _onScroll(ScrollNotification n) {
    final metrics = n.metrics;
    if (_tabs && metrics is PageMetrics) {
      // Another tab: its list starts at its top.
      final tab = metrics.page?.round() ?? 0;
      if (n is ScrollEndNotification && tab != _tab) {
        _tab = tab;
        _position = null;
        _scrolled.value = 0;
        if (_raised) setState(() => _raised = false);
      }
    } else if (n.depth == (_tabs ? 1 : 0)) {
      _follow(metrics, n.context);
    }
    return false;
  }

  void _toTop() {
    final position = _position;
    if (position == null || !position.hasPixels) return;
    // From far down it starts one screen below the top and glides the rest.
    position.jumpTo(math.min(position.pixels, position.viewportDimension));
    if (MediaQuery.disableAnimationsOf(context)) {
      position.jumpTo(0);
      return;
    }
    unawaited(
      position.animateTo(
        0,
        duration: WarmPopTokens.motionSlow,
        curve: WarmPopTokens.curveEnter,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      Positioned.fill(
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          sortKey: const OrdinalSortKey(1),
          child: NotificationListener<ScrollMetricsNotification>(
            // Another list, or one that got shorter.
            onNotification: (n) {
              if (n.depth == 0) _follow(n.metrics, n.context);
              return false;
            },
            child: NotificationListener<ScrollNotification>(
              onNotification: _onScroll,
              child: ValueListenableBuilder(
                valueListenable: _room,
                builder: (context, room, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    padding: MediaQuery.paddingOf(context).copyWith(top: room),
                  ),
                  child: child!,
                ),
                child: widget.child,
              ),
            ),
          ),
        ),
      ),
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        // A layer of its own: scrolling doesn't draw it again.
        child: RepaintBoundary(
          child: Semantics(
            container: true,
            explicitChildNodes: true,
            sortKey: const OrdinalSortKey(0),
            child: MeasureHeight(
              onHeight: (height) => _room.value = widget.titleShown
                  ? height
                  : height - kFloatingSize - 4 + _lower,
              child: TopFade(
                scrolled: _scrolled,
                // Solid behind the title when something stays under it.
                length: widget.below == null ? 56 : 24,
                child: SafeArea(
                  bottom: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Stack(
                        children: [
                          // Keeps its height, so the page stays where it is.
                          Visibility(
                            visible: widget.row == null,
                            maintainState: true,
                            maintainAnimation: true,
                            maintainSize: true,
                            child: _row(context),
                          ),
                          if (widget.row case final row?)
                            Positioned(top: 0, left: 12, right: 12, child: row),
                        ],
                      ),
                      ?widget.below,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ],
  );

  Widget _row(BuildContext context) {
    final back =
        widget.leading ??
        ((ModalRoute.of(context)?.impliesAppBarDismissal ?? false)
            ? const FloatingBack()
            : null);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (back != null) ...[back, const SizedBox(width: kFloatingGap)],
          Expanded(
            child: Align(
              alignment: AlignmentDirectional.topStart,
              heightFactor: 1,
              child: widget.titleShown
                  ? _TitlePill(
                      title: widget.title,
                      subtitle: widget.subtitle,
                      style: widget.titleStyle ?? pageTitleStyle(context),
                      onTap: _raised ? _toTop : null,
                    )
                  : Semantics(
                      container: true,
                      namesRoute: true,
                      header: true,
                      label: widget.title,
                      child: const SizedBox.square(dimension: kFloatingSize),
                    ),
            ),
          ),
          for (final action in widget.actions) ...[
            const SizedBox(width: kFloatingGap),
            action,
          ],
        ],
      ),
    );
  }
}

/// A page's title: a heading at rest, a pill that goes to the top once there
/// is something above ([onTap]).
class _TitlePill extends StatelessWidget {
  const _TitlePill({
    required this.title,
    this.subtitle,
    required this.style,
    this.onTap,
  });

  final String title;
  final String? subtitle;
  final TextStyle style;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final raised = onTap != null;
    Color shown(Color c) => raised ? c : c.withValues(alpha: 0);
    final corners = BorderRadius.circular(WarmPopTokens.radiusXl);
    return AnimatedContainer(
      duration: motionOf(context, WarmPopTokens.motionFast),
      constraints: const BoxConstraints(minHeight: kFloatingSize),
      decoration: BoxDecoration(
        color: shown(t.surface),
        border: Border.all(color: shown(t.line)),
        borderRadius: corners,
        boxShadow: WarmPopTokens.cardShadow(shown(t.shadow)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Semantics(
          // What the screen reader says when the page opens.
          namesRoute: true,
          header: true,
          button: raised,
          onTapHint: raised ? 'Go to the top' : null,
          child: InkWell(
            onTap: onTap,
            borderRadius: corners,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 15),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                widthFactor: 1,
                heightFactor: 1,
                // A title is big already: it stops growing where Material's
                // app bar stops too, and wraps before it is cut.
                child: MediaQuery.withClampedTextScaling(
                  maxScaleFactor: 1.34,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: subtitle == null ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                      if (subtitle case final line?)
                        Text(
                          line,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: AppType.footnote,
                            height: 18 / AppType.footnote,
                            color: t.inkSoft,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
