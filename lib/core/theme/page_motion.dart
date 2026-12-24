import 'dart:async';
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import 'tokens.dart';

bool get _reduced => WidgetsBinding
    .instance
    .platformDispatcher
    .accessibilityFeatures
    .disableAnimations;

/// How a page arrives; back is the same path the other way (wave 6).
enum PageMotion {
  /// Over the full width, while the page below moves a little and darkens.
  slide,

  /// Out of the thing that was tapped, and back into it.
  grow,

  /// In place: the top-level switches (splash, sign-in, Home).
  fade,

  /// See-through, and nothing moves by itself: the photo or video in it flies
  /// (`MediaHero`), and the page fades its ground and bars with the route's
  /// animation.
  photo,
}

/// The one page route. It runs on [WarmPopTokens.springPage], so it can be
/// turned round at any moment and keeps its speed, and on Android 15 the page
/// sits under the finger during a back swipe. Reduced motion (L7): a 150 ms
/// fade.
class KbPageRoute<T> extends PageRoute<T> {
  /// Slides, or grows out of [from]: the tapped thing's place on the screen
  /// ([rectOnScreen]).
  KbPageRoute({required WidgetBuilder builder, this.from, super.settings})
    : _builder = builder,
      motion = from == null ? PageMotion.slide : PageMotion.grow;

  /// See [PageMotion.photo].
  KbPageRoute.photo({required WidgetBuilder builder, super.settings})
    : _builder = builder,
      from = null,
      motion = PageMotion.photo;

  KbPageRoute._page(KbPage<T> page)
    : _builder = null,
      from = null,
      motion = page.motion,
      super(settings: page);

  final WidgetBuilder? _builder;
  final PageMotion motion;
  final Rect? from;

  /// How the page above arrived: [PageMotion.slide] moves this one aside.
  PageMotion _above = PageMotion.slide;

  bool get _springs => motion != PageMotion.fade && !_reduced;

  @override
  bool get opaque => motion != PageMotion.photo;

  /// For a page dragged away by its own gesture: call it right before the pop,
  /// with the finger's speed in pages per second.
  void leaveAt(double speed) => _finger = -speed.abs().clamp(0.0, 8.0);

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  /// Only the fades; the spring sets its own time.
  @override
  Duration get transitionDuration => WarmPopTokens.motionFast;

  @override
  Simulation? createSimulation({required bool forward}) {
    if (!_springs) return null;
    final c = controller!;
    final v = _finger ?? c.velocity;
    _finger = null;
    return _AfterFirstFrame(
      SpringSimulation(
        forward ? WarmPopTokens.springPage : WarmPopTokens.springOut,
        c.value,
        forward ? 1 : 0,
        v,
        // Ends under a pixel away, so the page below stops drawing soon.
        tolerance: const Tolerance(distance: .001, velocity: .02),
        snapToEnd: true,
      ),
    );
  }

  // The back swipe. The finger's speed, in pages per second, goes into the
  // spring on release.
  double? _finger;
  double _at = 1;
  final _clock = Stopwatch();

  @override
  void handleStartBackGesture({double progress = 0}) {
    _at = progress;
    _finger = null;
    _clock
      ..reset()
      ..start();
    super.handleStartBackGesture(progress: progress);
  }

  @override
  void handleUpdateBackGestureProgress({required double progress}) {
    final seconds = _clock.elapsedMicroseconds / 1e6;
    if (seconds > .004) {
      _finger = ((progress - _at) / seconds).clamp(-8.0, 8.0);
      _at = progress;
      _clock.reset();
    }
    super.handleUpdateBackGestureProgress(progress: progress);
  }

  // Flutter's own release starts again from the resting place, which jumps.
  @override
  void handleCommitBackGesture() {
    final nav = navigator;
    nav?.didStopUserGesture();
    if (isCurrent) nav?.pop();
  }

  @override
  void handleCancelBackGesture() {
    navigator?.didStopUserGesture();
    if (createSimulation(forward: true) case final back?) {
      controller!.animateWith(back);
    } else {
      controller!.forward();
    }
  }

  @override
  bool canTransitionTo(TransitionRoute<dynamic> nextRoute) =>
      nextRoute is KbPageRoute &&
      (nextRoute.motion == PageMotion.slide ||
          nextRoute.motion == PageMotion.grow);

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    if (nextRoute is KbPageRoute) _above = nextRoute.motion;
    super.didChangeNext(nextRoute);
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) => Semantics(
    scopesRoute: true,
    explicitChildNodes: true,
    child: switch (settings) {
      final KbPage<T> page => page.child,
      _ => _builder!(context),
    },
  );

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return FadeTransition(opacity: animation, child: child);
    }
    final page = _Below(route: this, above: secondaryAnimation, child: child);
    // Back plays the flight; there is no page to hold under the finger.
    if (motion == PageMotion.photo) return page;
    return _BackSwipe(
      route: this,
      child: switch (motion) {
        PageMotion.slide => _Slide(animation: animation, child: page),
        PageMotion.grow => _Grow(
          animation: animation,
          from: from!,
          child: page,
        ),
        PageMotion.fade ||
        PageMotion.photo => FadeTransition(opacity: animation, child: page),
      },
    );
  }
}

/// The first frame of a push builds the whole page, up to 60 ms on a slow
/// phone. The motion's clock starts after it, or the page would skip the first
/// part of its way.
class _AfterFirstFrame extends Simulation {
  _AfterFirstFrame(this._motion) : super(tolerance: _motion.tolerance);

  final Simulation _motion;
  double? _late;

  static const _frame = 1 / 60;
  static const _most = .1;

  double _clock(double time) {
    if (time <= 0) return 0;
    return time - (_late ??= (time - _frame).clamp(0, _most).toDouble());
  }

  @override
  double x(double time) => _motion.x(_clock(time));

  @override
  double dx(double time) => _motion.dx(_clock(time));

  @override
  bool isDone(double time) => _motion.isDone(_clock(time));
}

/// [KbPageRoute] for the router.
class KbPage<T> extends Page<T> {
  const KbPage({
    required this.child,
    this.motion = PageMotion.slide,
    super.key,
    super.name,
    super.arguments,
    super.restorationId,
  }) : assert(motion != PageMotion.grow, 'push a KbPageRoute with `from`');

  final Widget child;
  final PageMotion motion;

  @override
  Route<T> createRoute(BuildContext context) => KbPageRoute<T>._page(this);
}

/// Where [context]'s widget is on the screen, for [KbPageRoute.from].
Rect rectOnScreen(BuildContext context) {
  final box = context.findRenderObject()! as RenderBox;
  return box.localToGlobal(Offset.zero) & box.size;
}

/// Ends when [context]'s page has arrived. Work the page doesn't show, like
/// telling the server that a chat is open, waits for it: it runs on the same
/// thread as the motion.
Future<void> pageArrived(BuildContext context) {
  final animation = ModalRoute.of(context)?.animation;
  if (animation == null || animation.status != AnimationStatus.forward) {
    return Future.value();
  }
  final done = Completer<void>();
  void check(AnimationStatus status) {
    if (status == AnimationStatus.forward) return;
    animation.removeStatusListener(check);
    done.complete();
  }

  animation.addStatusListener(check);
  return done.future;
}

double _side(BuildContext context) =>
    Directionality.of(context) == TextDirection.rtl ? -1 : 1;

class _Slide extends StatelessWidget {
  const _Slide({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  static const _edge = 14.0;

  @override
  Widget build(BuildContext context) {
    final side = _side(context);
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, child) => FractionalTranslation(
        translation: Offset(side * (1 - animation.value), 0),
        child: Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            child!,
            // Last, so the page keeps its place in the stack.
            if (animation.value < 1)
              PositionedDirectional(
                start: -_edge,
                top: 0,
                bottom: 0,
                width: _edge,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: AlignmentDirectional.centerStart,
                      end: AlignmentDirectional.centerEnd,
                      colors: [Color(0x00000000), Color(0x14000000)],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Its child, drawn as one picture of itself while [animation] runs. For
/// anything that changes size on the way: text drawn at a new size on every
/// frame missed up to 25 frames on the M52.
class PictureWhile extends StatefulWidget {
  const PictureWhile({super.key, required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  State<PictureWhile> createState() => _PictureWhileState();
}

class _PictureWhileState extends State<PictureWhile> {
  final _picture = SnapshotController();

  void _onStatus([AnimationStatus? _]) =>
      _picture.allowSnapshotting = widget.animation.isAnimating;

  @override
  void initState() {
    super.initState();
    widget.animation.addStatusListener(_onStatus);
    _onStatus();
  }

  @override
  void didUpdateWidget(PictureWhile old) {
    super.didUpdateWidget(old);
    if (old.animation == widget.animation) return;
    old.animation.removeStatusListener(_onStatus);
    widget.animation.addStatusListener(_onStatus);
    _onStatus();
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_onStatus);
    _picture.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      SnapshotWidget(controller: _picture, child: widget.child);
}

/// The page at its full size all the time, scaled into the growing card, so
/// nothing in it is laid out again.
class _Grow extends StatelessWidget {
  const _Grow({
    required this.animation,
    required this.from,
    required this.child,
  });

  final Animation<double> animation;
  final Rect from;
  final Widget child;

  static const _showBy = Interval(0, .45);

  // While it is still about the size of what was tapped, which shows through:
  // a full card would hide it to the end, and it would pop back in.
  static const _cardBy = Interval(0, .2);

  @override
  Widget build(BuildContext context) {
    final full = Offset.zero & MediaQuery.sizeOf(context);
    final bg = context.t.bg;
    final content = OverflowBox(
      alignment: Alignment.topLeft,
      minWidth: full.width,
      maxWidth: full.width,
      minHeight: full.height,
      maxHeight: full.height,
      child: AnimatedBuilder(
        animation: animation,
        child: PictureWhile(animation: animation, child: child),
        builder: (context, child) => Transform.scale(
          scale: lerpDouble(from.width / full.width, 1, animation.value)!,
          alignment: Alignment.topLeft,
          // The page fades in from under its own colour. Fading the page
          // itself would draw all of it in a layer of its own first.
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              color: bg.withValues(
                alpha: 1 - _showBy.transform(animation.value.clamp(0, 1)),
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
    return AnimatedBuilder(
      animation: animation,
      child: ColoredBox(color: bg, child: content),
      builder: (context, child) => Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fromRect(
            rect: Rect.lerp(from, full, animation.value)!,
            child: Opacity(
              opacity: _cardBy.transform(animation.value.clamp(0, 1)),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(
                  WarmPopTokens.radiusXl * (1 - animation.value),
                ),
                child: child,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// This page while another one moves over it: a little to the side (not when
/// that one grows out of it) and a little darker.
class _Below extends StatelessWidget {
  const _Below({required this.route, required this.above, required this.child});

  final KbPageRoute<dynamic> route;
  final Animation<double> above;
  final Widget child;

  static const _shift = .28;
  static const _dim = .10;

  @override
  Widget build(BuildContext context) {
    final side = _side(context);
    return AnimatedBuilder(
      animation: above,
      child: child,
      builder: (context, child) {
        final v = above.value;
        return FractionalTranslation(
          translation: Offset(
            route._above == PageMotion.slide ? -side * _shift * v : 0,
            0,
          ),
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: v == 0
                ? const BoxDecoration()
                : BoxDecoration(color: Colors.black.withValues(alpha: _dim * v)),
            child: child,
          ),
        );
      },
    );
  }
}

/// Android 15 reports a back swipe while it happens: the page goes where the
/// finger is. Older versions only say that it ended, and the page then leaves
/// on its spring.
class _BackSwipe extends StatefulWidget {
  const _BackSwipe({required this.route, required this.child});

  final KbPageRoute<dynamic> route;
  final Widget child;

  @override
  State<_BackSwipe> createState() => _BackSwipeState();
}

class _BackSwipeState extends State<_BackSwipe> with WidgetsBindingObserver {
  double _start = 0;

  /// 1 = the page is in place, 0 = the finger crossed the whole screen.
  double _progress(PredictiveBackEvent e) {
    final x = e.touchOffset?.dx;
    if (x == null) return 1 - e.progress;
    final moved = e.swipeEdge == SwipeEdge.left ? x - _start : _start - x;
    return (1 - moved / MediaQuery.sizeOf(context).width).clamp(0.0, 1.0);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) {
    final route = widget.route;
    if (backEvent.isButtonEvent || !route.isCurrent || !route.popGestureEnabled) {
      return false;
    }
    _start = backEvent.touchOffset?.dx ?? 0;
    route.handleStartBackGesture(progress: 1);
    return true;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent backEvent) => widget
      .route
      .handleUpdateBackGestureProgress(progress: _progress(backEvent));

  @override
  void handleCommitBackGesture() => widget.route.handleCommitBackGesture();

  @override
  void handleCancelBackGesture() => widget.route.handleCancelBackGesture();

  @override
  Widget build(BuildContext context) => widget.child;
}
