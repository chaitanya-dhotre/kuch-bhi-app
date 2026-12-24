import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:rive/rive.dart' as rive;

import '../../core/theme/tokens.dart';
import '../../core/utils/app_haptic.dart';

/// What the capybara does in a place (docs/design/pages/capybara-places.md).
/// Every one is a still picture, `assets/mascot/body/<name>.webp`. Those with
/// an [artboard] in `assets/mascot/capy3d.riv` also move, and start and end on
/// that same picture. Made by docs/design/mascot/rive.
enum CapyAct {
  /// Nothing here yet.
  sit,

  /// Nothing found: eyes closed.
  rest,

  /// Couldn't load.
  worried,

  /// The app icon's: the only resting one with its fruit.
  brand(room: 726 / 623),

  /// Waves twice when it appears.
  wave(artboard: 'Wave', trigger: 'wave'),

  /// Turn and nod for as long as they are on screen: only while something runs.
  search(artboard: 'Search'),
  read(artboard: 'Read'),

  /// Two hops when it appears.
  celebrate(artboard: 'Celebrate', trigger: 'celebrate', room: 726 / 623),

  /// The lock screen's: its eyes follow [Capy.dots].
  lock(artboard: 'Look');

  const CapyAct({this.artboard, this.trigger, this.room = 1});

  final String? artboard;

  /// Fired once when it appears.
  final String? trigger;

  /// How much larger its picture is than the others', at the same scale and on
  /// the same floor. It reaches over the top of its box.
  final double room;
}

/// How long [CapyAct.celebrate] takes, for a page that waits for it.
const kCapyCelebration = Duration(milliseconds: 2150);

/// The still pictures, ready to draw. Held outside Flutter's image cache,
/// which a chat full of photos empties: a page must never open without them.
class CapyPictures {
  CapyPictures._();

  static final _ready = <String, ui.Image>{};
  static Future<void>? _all;

  static ui.Image? of(String name) => _ready[name];

  static Future<void> load() => _all ??= Future.wait([
    for (final name in [...CapyAct.values.map((a) => a.name), 'lockWorried'])
      _load(name),
  ]);

  static Future<void> _load(String name) async {
    try {
      final bytes = await rootBundle.load('assets/mascot/body/$name.webp');
      final codec = await ui.instantiateImageCodec(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      _ready[name] = (await codec.getNextFrame()).image;
      codec.dispose();
    } catch (e) {
      debugPrint('[Capy] $name: $e');
    }
  }
}

/// One moving capybara. The real one wraps Rive; tests fake it.
abstract class CapyRig {
  Widget get view;

  /// It has a picture on screen. Until then the still one stays.
  bool get drawn;

  /// It stands on its first pose until this.
  void start();
  void fire(String trigger);
  void setDots(double dots);
  void setWorried(bool worried);
  void dispose();
}

abstract class CapySource {
  CapyRig create(CapyAct act);
}

/// Loads the `.riv` once per app run. `null` = it could not load: the still
/// pictures stay.
class CapyLoader {
  CapyLoader._();

  static Future<CapySource?>? _pending;

  /// The loaded source once ready.
  static CapySource? ready;

  /// Tests set a fake (or null) here before pumping.
  @visibleForTesting
  static set debugSource(CapySource? source) {
    ready = source;
    _pending = Future.value(source);
  }

  static Future<CapySource?> get source => _pending ??= _load();

  static Future<CapySource?> _load() async {
    // The host test VM has no Rive native library.
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return null;
    }
    try {
      final file = await rive.File.asset(
        'assets/mascot/capy3d.riv',
        riveFactory: rive.Factory.rive,
      );
      return ready = file == null ? null : _RiveCapySource(file);
    } catch (e) {
      debugPrint('[Capy] load failed: $e');
      return null;
    }
  }
}

class _RiveCapySource implements CapySource {
  _RiveCapySource(this.file);
  final rive.File file;

  @override
  CapyRig create(CapyAct act) {
    final c = rive.RiveWidgetController(
      file,
      artboardSelector: rive.ArtboardSelector.byName(act.artboard!),
    )..active = false;
    return _RiveCapyRig(c, c.dataBind(rive.DataBind.auto()));
  }
}

class _RiveCapyRig implements CapyRig {
  _RiveCapyRig(this.controller, this.vmi);
  final rive.RiveWidgetController controller;
  final rive.ViewModelInstance vmi;
  final _key = GlobalKey();

  @override
  late final Widget view = rive.RiveWidget(
    key: _key,
    controller: controller,
    fit: rive.Fit.contain,
    hitTestBehavior: rive.RiveHitTestBehavior.none,
  );

  @override
  bool get drawn {
    final box = _key.currentContext?.findRenderObject();
    return box is rive.RiveNativeRenderBox && box.renderTexture.isReady;
  }

  @override
  void start() => controller.active = true;
  @override
  void fire(String trigger) => vmi.trigger(trigger)?.trigger();
  @override
  void setDots(double dots) => vmi.number('dots')?.value = dots;
  @override
  void setWorried(bool worried) => vmi.boolean('worried')?.value = worried;
  @override
  void dispose() {
    vmi.dispose();
    controller.dispose();
  }
}

/// The capybara, whole body. Decorative: it never blocks or announces
/// anything, and it only moves while something happens. At rest it draws
/// nothing.
class Capy extends StatefulWidget {
  const Capy(
    this.act, {
    super.key,
    this.size = 120,
    this.hops = 0,
    this.hopOnTap = false,
    this.dots = 0,
    this.worried = false,
  });

  final CapyAct act;

  /// Side of the square box, dp.
  final double size;

  /// Each increase is one hop.
  final int hops;
  final bool hopOnTap;

  /// [CapyAct.lock]: how many digits are in, 0 to 6.
  final int dots;
  final bool worried;

  @override
  State<Capy> createState() => _CapyState();
}

class _CapyState extends State<Capy> with TickerProviderStateMixin {
  CapyRig? _rig;

  /// The rig has taken over from the still picture, or is about to.
  bool _moves = false;
  bool _waiting = false;

  /// The 3D model's own hop: up and down in 56 frames of 60, along a sine.
  late final _hop = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 933), // motion-allow: the 3D clip's hop
  );
  late final AnimationController _dots = AnimationController.unbounded(
    vsync: this,
    value: widget.dots.toDouble(),
  )..addListener(() => _rig?.setDots(_dots.value));

  @override
  void initState() {
    super.initState();
    void again(_) => mounted ? setState(() {}) : null;
    if (CapyPictures.of(_picture) == null) CapyPictures.load().then(again);
    if (widget.act.artboard != null && CapyLoader.ready == null) {
      CapyLoader.source.then(again);
    }
  }

  String get _picture => widget.act == CapyAct.lock && widget.worried
      ? 'lockWorried'
      : widget.act.name;

  void _dropRig() {
    _rig?.dispose();
    _rig = null;
    _moves = false;
  }

  void _makeRig(CapySource source) {
    final CapyRig rig;
    try {
      rig = source.create(widget.act);
    } catch (e) {
      debugPrint('[Capy] ${widget.act.name} failed: $e');
      return;
    }
    _rig = rig
      ..setDots(_dots.value)
      ..setWorried(widget.worried);
    _takeOver(rig, 0);
  }

  /// Rive needs a few frames for its first picture. Two more, and the still one
  /// can go without a blink. Not in sight, it never comes: then the next build
  /// waits again.
  void _takeOver(CapyRig rig, int frame, [int drawn = 0]) {
    _waiting = frame < 60;
    if (!_waiting) return;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        if (!mounted || !identical(rig, _rig)) return;
        if (drawn < 2) return _takeOver(rig, frame + 1, rig.drawn ? drawn + 1 : 0);
        _waiting = false;
        setState(() => _moves = true);
        rig.start();
        if (widget.act.trigger case final trigger?) rig.fire(trigger);
      })
      ..scheduleFrame();
  }

  @override
  void didUpdateWidget(Capy old) {
    super.didUpdateWidget(old);
    if (old.act != widget.act) _dropRig();
    if (old.dots != widget.dots) {
      _dots.animateTo(
        widget.dots.toDouble(),
        duration: WarmPopTokens.motionBase,
        curve: WarmPopTokens.curveMove,
      );
    }
    if (old.worried != widget.worried) _rig?.setWorried(widget.worried);
    if (widget.hops > old.hops) _hopOnce();
  }

  void _hopOnce() {
    if (!MediaQuery.disableAnimationsOf(context)) _hop.forward(from: 0);
  }

  @override
  void dispose() {
    _rig?.dispose();
    _hop.dispose();
    _dots.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final act = widget.act;
    if (MediaQuery.disableAnimationsOf(context)) {
      _dropRig();
    } else if (_rig case final rig?) {
      if (!_moves && !_waiting) _takeOver(rig, 0);
    } else if (CapyLoader.ready case final source? when act.artboard != null) {
      _makeRig(source);
    }
    final rig = _rig;
    final side = widget.size * act.room;
    Widget child = OverflowBox(
      alignment: Alignment.bottomCenter,
      minWidth: side,
      maxWidth: side,
      minHeight: side,
      maxHeight: side,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (!_moves)
            RawImage(
              key: const ValueKey('capy-still'),
              image: CapyPictures.of(_picture),
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
            ),
          if (rig != null) KeyedSubtree(key: ObjectKey(rig), child: rig.view),
        ],
      ),
    );
    child = AnimatedBuilder(
      animation: _hop,
      child: child,
      builder: (context, child) => Transform.translate(
        offset: Offset(0, -.109 * widget.size * math.sin(math.pi * _hop.value)),
        child: child,
      ),
    );
    if (widget.hopOnTap) {
      child = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _hopOnce();
          appHaptic(HapticsType.light);
        },
        child: child,
      );
    }
    return ExcludeSemantics(
      child: RepaintBoundary(
        child: SizedBox.square(dimension: widget.size, child: child),
      ),
    );
  }
}
