import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:video_compress/video_compress.dart';
import 'package:video_player/video_player.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/app_haptic.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_chip.dart';
import '../../../core/widgets/app_dialog.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../services/media_upload_service.dart';
import '../../chat/message_offline_policy.dart';
import '../media_crop.dart';

class MediaEditResult {
  const MediaEditResult({
    this.file,
    this.trimStart,
    this.trimEnd,
    this.sourceDuration,
    this.formatHint,
    this.sourcePath,
    this.type,
  });
  final File? file;
  final int? trimStart;
  final int? trimEnd;
  final int? sourceDuration;
  final String? formatHint;

  /// Album mode: the item this result belongs to (an edited item's [file] is
  /// the exported copy). Null in single mode.
  final String? sourcePath;
  final String? type;
}

/// One file in the editor's album mode.
class MediaEditItem {
  const MediaEditItem({required this.file, required this.type});
  final File file;
  final String type; // 'image' | 'video'
}

/// Per-item editor state. Each album item keeps its own crop, drawing,
/// rotate and trim while another item is selected (12.5 B4).
class _AlbumEntry {
  _AlbumEntry(this.file, this.type);
  final File file;
  final String type;
  ui.Image? image;
  VideoPlayerController? video;
  String tool = 'Crop';
  late MediaCrop crop;
  int turns = 0; // quarters, already in [image]
  late bool upright; // names the ratios: 4:5 or 5:4
  int colorIndex = 0;
  final List<MediaStroke> strokes = [];
  bool trimmed = false, failed = false, ready = false, gif = false;
  bool loading = false;
  RangeValues range = const RangeValues(0, 0);
  String formatHint = 'jpeg';
  bool get videoType => type == 'video';

  Size get photo => Size(image!.width.toDouble(), image!.height.toDouble());
  bool get edited =>
      trimmed ||
      image != null &&
          (turns % 4 != 0 || strokes.isNotEmpty || !crop.isWhole(photo));

  /// A video's picture for the strip; null if the file can't be read.
  late final Future<Uint8List?> stripThumb = VideoCompress.getByteThumbnail(
    file.path,
    quality: 75,
  ).onError((_, __) => null);
}

class MediaEditScreen extends StatefulWidget {
  const MediaEditScreen({super.key, required this.file, required this.type})
    : items = null;
  const MediaEditScreen.album({super.key, required this.items})
    : file = null,
      type = null;

  /// Single mode: one file and its type. Album mode: [items] in pick order.
  final File? file;
  final String? type;
  final List<MediaEditItem>? items;

  @override
  State<MediaEditScreen> createState() => _MediaEditScreenState();
}

class _MediaEditScreenState extends State<MediaEditScreen>
    with SingleTickerProviderStateMixin {
  static const drawColors = <Color>[
    Color(0xFFFFFFFF),
    Color(0xFF000000),
    Color(0xFFE5484D),
    Color(0xFFEFA00B),
    Color(0xFF0E9F6E),
    Color(0xFF4A6FA5),
  ];
  static const colorNames = <String>[
    'White',
    'Black',
    'Red',
    'Orange',
    'Green',
    'Blue',
  ];
  late final List<_AlbumEntry> _entries = widget.items == null
      ? [_AlbumEntry(widget.file!, widget.type!)]
      : [for (final item in widget.items!) _AlbumEntry(item.file, item.type)];
  int _index = 0;

  /// The plugin reads each picture on the UI thread, so the strip's wait
  /// until the first item is on screen.
  bool _stripThumbs = false;
  _AlbumEntry get _cur => _entries[_index];
  bool get _album => _entries.length > 1;

  ui.Image? get _image => _cur.image;
  VideoPlayerController? get _video => _cur.video;
  String get _tool => _cur.tool;
  int get _colorIndex => _cur.colorIndex;
  List<MediaStroke> get _strokes => _cur.strokes;
  bool get _failed => _cur.failed;
  bool get _ready => _cur.ready;
  bool get _gif => _cur.gif;
  RangeValues get _range => _cur.range;
  set _range(RangeValues v) => _cur.range = v;
  String get _formatHint => _cur.formatHint;
  bool get _videoType => _cur.videoType;

  @override
  void initState() {
    super.initState();
    _settle = AnimationController(
      vsync: this,
      duration: WarmPopTokens.motionBase,
      value: 1,
    );
    _load();
  }

  Future<void> _load() async {
    final entry = _cur;
    if (entry.loading || entry.ready) return;
    entry.loading = true;
    try {
      if (entry.videoType) {
        final video = VideoPlayerController.file(entry.file);
        entry.video = video;
        await video.initialize();
        video.addListener(() => _keepInRange(entry, video));
        final end = video.value.duration.inSeconds.clamp(0, 300).toDouble();
        entry.range = RangeValues(0, end);
      } else {
        final bytes = await entry.file.readAsBytes();
        entry.formatHint = MediaUploadService.imageFormatHint(bytes);
        entry.gif =
            entry.file.path.toLowerCase().endsWith('.gif') ||
            await MediaUploadService.isAnimatedImage(entry.file);
        final codec = await ui.instantiateImageCodecWithSize(
          await ui.ImmutableBuffer.fromUint8List(bytes),
          getTargetSize: _editSize,
        );
        final image = (await codec.getNextFrame()).image;
        entry.image = image;
        entry.crop = MediaCrop.whole(entry.photo);
        entry.upright = image.height > image.width;
      }
      entry.ready = true;
    } catch (error) {
      debugPrint('[MediaEdit] source load failed: $error');
      entry.failed = true;
      if (mounted && _cur == entry) {
        showToast(
          context,
          entry.videoType
              ? "Couldn't open that video."
              : "Couldn't use that photo.",
          error: true,
        );
        Navigator.of(context).removeRoute(ModalRoute.of(context)!, null);
      }
    } finally {
      entry.loading = false;
    }
    if (mounted) setState(() => _stripThumbs = true);
  }

  void _select(int index) {
    if (index == _index) return;
    _video?.pause();
    _letGo();
    setState(() => _index = index);
    if (!_cur.ready && !_cur.loading) _load();
  }

  void _remove(int index) {
    if (_entries.length <= 1) return;
    final removed = _entries.removeAt(index);
    removed.video?.dispose();
    removed.image?.dispose();
    setState(() {
      if (index < _index) _index--;
      if (_index >= _entries.length) _index = _entries.length - 1;
    });
    if (!_cur.ready && !_cur.loading) _load();
  }

  Future<void> _close() async {
    final anyEdited = _entries.any((entry) => entry.edited);
    if (anyEdited) {
      final discard = await showConfirmDialog(
        context: context,
        title: 'Discard changes?',
        body: 'Your crop and drawing will be lost.',
        confirmLabel: 'Discard',
        destructive: true,
      );
      if (!discard || !mounted) return;
    }
    Navigator.of(context).removeRoute(ModalRoute.of(context)!, null);
  }

  String _time(double seconds) =>
      '${seconds ~/ 60}:${(seconds.toInt() % 60).toString().padLeft(2, '0')}';

  // ── Crop and draw ─────────────────────────────────────────────

  /// The room for the photo; handles and back swipes keep clear of its edges.
  Size _area = Size.zero;

  /// Fingers on the photo. Raw pointers: the frame follows from the first dp.
  final _fingers = <int, Offset>{};

  /// The view a drag began on, and what it does there.
  CropView? _held;
  MediaCrop? _heldCrop;
  Offset _heldAt = Offset.zero;
  double _heldSpread = 0;
  Offset? _handle; // a corner or side, each -1, 0 or 1
  Rect? _dragged; // the frame while a handle moves it
  bool _turning = false; // the dial is moving

  /// After a ratio, a reset or a dragged corner the frame moves to its place.
  late final AnimationController _settle;
  CropView? _settleFrom;

  CropView get _target => CropView.of(_cur.crop.fit(_cur.photo), _area);

  CropView get _view {
    final frame = _dragged;
    if (frame != null) return _held!.withFrame(frame);
    final from = _settleFrom;
    if (from == null || _settle.isCompleted) return _target;
    return CropView.lerp(
      from,
      _target,
      WarmPopTokens.curveEnter.transform(_settle.value),
    );
  }

  void _setCrop(MediaCrop crop) {
    _settleFrom = _view;
    setState(() {
      _dragged = null;
      _cur.crop = crop;
    });
    MediaQuery.disableAnimationsOf(context)
        ? _settle.value = 1
        : _settle.forward(from: 0);
  }

  void _letGo() {
    _fingers.clear();
    _held = null;
    _handle = null;
    _dragged = null;
    _settle.value = 1;
  }

  /// Every finger down or up starts a new hold, so nothing jumps.
  void _hold() {
    final all = _fingers.values.toList();
    if (all.isEmpty) return;
    _held = _target;
    _heldCrop = _cur.crop;
    _heldAt = all.reduce((a, b) => a + b) / all.length.toDouble();
    _heldSpread = all.length < 2 ? 0 : (all[0] - all[1]).distance;
  }

  Offset? _handleAt(Offset p) {
    final f = _view.frame;
    for (final side in const [
      Offset(-1, -1), Offset(1, -1), Offset(-1, 1), Offset(1, 1), //
    ]) {
      final corner = Offset(side.dx * f.width / 2, side.dy * f.height / 2);
      if ((p - corner).distance <= 32) return side;
    }
    if (_cur.crop.ratio != null) return null;
    if (p.dy.abs() < f.height / 2 && (p.dx.abs() - f.width / 2).abs() <= 24) {
      return Offset(p.dx.sign, 0);
    }
    if (p.dx.abs() < f.width / 2 && (p.dy.abs() - f.height / 2).abs() <= 24) {
      return Offset(0, p.dy.sign);
    }
    return null;
  }

  void _down(PointerDownEvent e, Offset middle) {
    final p = e.localPosition - middle;
    _settle.value = 1;
    _fingers[e.pointer] = p;
    if (_tool == 'Draw') {
      if (_fingers.length > 1) return;
      // 4 dp at the size the whole photo has on this screen.
      final whole = CropView.of(MediaCrop.whole(_cur.photo), _area);
      setState(
        () => _strokes.add(
          MediaStroke(
            drawColors[_colorIndex],
            4 / whole.zoom,
            _target.toPhoto(p),
          ),
        ),
      );
      return;
    }
    if (_fingers.length == 1) {
      _handle = _handleAt(p);
    } else if (_handle != null) {
      if (_dragged != _held!.frame) return; // it is being dragged already
      _handle = _dragged = null; // a pinch that began on a corner
    }
    setState(() {
      _hold();
      if (_handle != null) _dragged = _held!.frame;
    });
  }

  void _move(PointerMoveEvent e, Offset middle) {
    if (!_fingers.containsKey(e.pointer)) return;
    final p = e.localPosition - middle;
    _fingers[e.pointer] = p;
    if (_tool == 'Draw') {
      if (_fingers.keys.first != e.pointer || _strokes.isEmpty) return;
      setState(() => _strokes.last.points.add(_target.toPhoto(p)));
      return;
    }
    final held = _held;
    if (held == null) return;
    final photo = _cur.photo;
    final handle = _handle;
    if (handle != null) {
      if (_fingers.keys.first != e.pointer) return; // a second finger waits
      final ratio = _cur.crop.ratio;
      setState(
        () => _dragged = dragCropFrame(
          held.frame,
          handle,
          p - _heldAt,
          ratio: ratio,
          least: math.max(64, math.min(64, photo.shortestSide) * held.zoom),
          allowed: (f) => held.cropOf(f, ratio).inside(photo),
        ),
      );
      return;
    }
    final all = _fingers.values.toList();
    final at = all.reduce((a, b) => a + b) / all.length.toDouble();
    final by = _heldSpread < 1 || all.length < 2
        ? 1.0
        : (all[0] - all[1]).distance / _heldSpread;
    // The photo point that was under the fingers stays under them.
    final under = held.toPhoto(_heldAt);
    final crop = _heldCrop!.zoomed(math.max(by, .05), photo);
    final view = CropView.of(crop.fit(photo), _area);
    final kept = crop.copyWith(centre: view.centreFor(under, at)).fit(photo);
    setState(
      () => _cur.crop = (by == 1 ? _heldCrop! : crop).copyWith(
        centre: kept.centre,
      ),
    );
  }

  void _up(PointerEvent e) {
    if (_fingers.remove(e.pointer) == null) return;
    if (_tool == 'Draw') {
      // A tap leaves no line, and nothing to undo.
      if (_fingers.isEmpty &&
          _strokes.isNotEmpty &&
          _strokes.last.points.length < 2) {
        setState(_strokes.removeLast);
      }
      return;
    }
    final frame = _dragged;
    if (frame != null) {
      if (_fingers.isNotEmpty) return;
      final moved = frame != _held!.frame;
      final crop = _held!.cropOf(frame, _cur.crop.ratio);
      _handle = null;
      moved ? _setCrop(crop) : setState(() => _dragged = null);
      return;
    }
    setState(_hold);
  }

  void _pickRatio(double? ratio) => _setCrop(
    ratio == null
        // Free keeps the frame as it is; its sides can now move.
        ? _cur.crop.fit(_cur.photo).withRatio(null)
        : _cur.crop.withRatio(ratio),
  );

  void _straighten(double degrees) => setState(() {
    _settle.value = 1;
    _cur.crop = _cur.crop.copyWith(angle: degrees * math.pi / 180);
  });

  bool _busy = false; // a rotate or an export is running

  Future<void> _rotate() async {
    if (_busy) return;
    _busy = true;
    _letGo();
    final entry = _cur;
    final old = entry.image!;
    final size = entry.photo;
    try {
      final next = await rotateMediaImageClockwise(old);
      if (!mounted) return next.dispose();
      for (final stroke in entry.strokes) {
        for (var i = 0; i < stroke.points.length; i++) {
          stroke.points[i] = rotateMediaPointClockwise(stroke.points[i], size);
        }
      }
      setState(() {
        entry.crop = entry.crop.turned(size);
        entry.image = next;
        entry.turns++;
        entry.upright = !entry.upright;
      });
      old.dispose();
    } finally {
      _busy = false;
    }
  }

  /// The preview plays only the trimmed range, and its position label
  /// follows playback.
  void _keepInRange(_AlbumEntry entry, VideoPlayerController video) {
    final v = video.value;
    if (v.isPlaying &&
        v.position >= Duration(seconds: entry.range.end.round())) {
      video.pause();
      video.seekTo(Duration(seconds: entry.range.start.round()));
    }
    if (mounted && _cur == entry) setState(() {});
  }

  void _togglePlay() {
    final v = _video!.value;
    if (v.isPlaying) {
      _video!.pause();
      return;
    }
    final start = Duration(seconds: _range.start.round());
    if (v.position < start ||
        v.position >= Duration(seconds: _range.end.round())) {
      _video!.seekTo(start);
    }
    _video!.play();
  }

  Future<File?> _exportEntry(_AlbumEntry entry) async {
    if (entry.image == null) return null;
    final bytes = await mediaCropPngBytes(
      image: entry.image!,
      crop: entry.crop,
      strokes: entry.strokes,
    );
    final file = File(
      '${Directory.systemTemp.path}/media_edit_${DateTime.now().microsecondsSinceEpoch}.png',
    );
    await file.writeAsBytes(bytes);
    return file;
  }

  Future<void> _send() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _finish();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finish() async {
    // Opened as an album → a list back, even after Remove left one item.
    if (widget.items != null) {
      final results = <MediaEditResult>[];
      for (final entry in _entries) {
        final file = entry.videoType || entry.gif || !entry.edited
            ? null
            : await _exportEntry(entry);
        results.add(
          MediaEditResult(
            file: file,
            trimStart: entry.videoType ? entry.range.start.round() : null,
            trimEnd: entry.videoType ? entry.range.end.round() : null,
            sourceDuration: entry.videoType
                ? entry.video?.value.duration.inSeconds
                : null,
            formatHint: entry.videoType ? null : entry.formatHint,
            sourcePath: entry.file.path,
            type: entry.type,
          ),
        );
      }
      if (!mounted) return;
      Navigator.of(context).removeRoute(ModalRoute.of(context)!, results);
      return;
    }
    final file = _videoType || _gif || !_cur.edited
        ? null
        : await _exportEntry(_cur);
    if (!mounted) return;
    Navigator.of(context).removeRoute(
      ModalRoute.of(context)!,
      MediaEditResult(
        file: file,
        trimStart: _videoType ? _range.start.round() : null,
        trimEnd: _videoType ? _range.end.round() : null,
        sourceDuration: _videoType ? _video?.value.duration.inSeconds : null,
        formatHint: _videoType ? null : _formatHint,
      ),
    );
  }

  @override
  void dispose() {
    _settle.dispose();
    for (final entry in _entries) {
      entry.video?.dispose();
      entry.image?.dispose();
    }
    super.dispose();
  }

  /// B4: the album's item strip. 56dp thumbnails above the tool row; the
  /// selected one is ringed in accent, and its Remove button (48dp target)
  /// drops it. Hidden while only one item is left.
  Widget _albumStrip(BuildContext context) {
    final t = context.t;
    return SizedBox(
      height: 64,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        itemCount: _entries.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final entry = _entries[i];
          final selected = i == _index;
          return Semantics(
            button: true,
            selected: selected,
            label:
                'Item ${i + 1} of ${_entries.length}'
                '${selected ? ', selected' : ''}',
            excludeSemantics: true,
            child: GestureDetector(
              onTap: () => _select(i),
              child: SizedBox(
                width: 56,
                height: 56,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Positioned.fill(
                      child: DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: selected
                                ? t.accent
                                : t.surface.withValues(alpha: 0),
                            width: 2,
                          ),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: entry.videoType
                              ? _VideoStripThumb(
                                  key: ValueKey('strip-${entry.file.path}'),
                                  path: entry.file.path,
                                  picture: _stripThumbs
                                      ? entry.stripThumb
                                      : null,
                                )
                              : Image.file(
                                  entry.file,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) =>
                                      ColoredBox(color: t.surface2),
                                ),
                        ),
                      ),
                    ),
                    if (selected)
                      Positioned(
                        top: -10,
                        right: -10,
                        child: Semantics(
                          button: true,
                          label: 'Remove',
                          excludeSemantics: true,
                          child: GestureDetector(
                            onTap: () => _remove(i),
                            child: SizedBox(
                              width: 48,
                              height: 48,
                              child: Center(
                                child: Container(
                                  width: 24,
                                  height: 24,
                                  decoration: BoxDecoration(
                                    color: t.bg.withValues(alpha: .6),
                                    shape: BoxShape.circle,
                                  ),
                                  child: Icon(
                                    AppIcons.close,
                                    size: 14,
                                    color: t.ink,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) return const SizedBox.shrink();
    final t = context.t;
    final trimMax = (_video?.value.duration.inSeconds.toDouble() ?? 1)
        .clamp(1, 300)
        .toDouble();
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final top = Row(
      children: [
        IconButton(
          tooltip: 'Close',
          onPressed: _close,
          icon: const Icon(AppIcons.close),
        ),
        const Spacer(),
        if (!_videoType && !_gif)
          TextButton(
            onPressed: _ready ? _rotate : null,
            child: const Text('Rotate', semanticsLabel: 'Rotate'),
          ),
      ],
    );
    final media = _videoType
        ? Center(
            child: _video?.value.isInitialized == true
                ? GestureDetector(
                    onTap: _togglePlay,
                    child: AspectRatio(
                      aspectRatio: _video!.value.aspectRatio,
                      child: VideoPlayer(_video!),
                    ),
                  )
                : const SizedBox.shrink(),
          )
        : _image == null
        ? const SizedBox.expand()
        : _gif
        ? Center(child: Image.file(_cur.file))
        : _photo(t);
    final tools = _videoType
        ? Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                '${_time((_video?.value.position.inMilliseconds ?? 0) / 1000)}'
                '  ·  Length ${_time(_range.end - _range.start)}',
                style: const TextStyle(
                  fontFeatures: [ui.FontFeature.tabularFigures()],
                ),
              ),
              _AccessibleTrim(
                range: _range,
                max: trimMax,
                time: _time,
                changed: (v) => setState(() {
                  // The preview jumps to the handle that moved.
                  final moved = v.start != _range.start ? v.start : v.end;
                  _range = v;
                  _cur.trimmed = true;
                  _video?.pause();
                  _video?.seekTo(Duration(seconds: moved.round()));
                }),
              ),
            ],
          )
        : _gif
        ? const Center(child: Text(kGifSentAsIs))
        : _photoTools(context);
    final controls = [
      if (_album) _albumStrip(context),
      // In an album every kind takes the photo tools' room (tabs, dial and
      // chips), so the strip stays where it is.
      _album && (_videoType || _gif)
          ? SizedBox(
              height: 136 + MediaQuery.textScalerOf(context).scale(18),
              child: tools,
            )
          : tools,
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: AppButton(
          key: const Key('media-editor-send'),
          onPressed: _ready && !_busy ? _send : null,
          child: const Text('Send'),
        ),
      ),
    ];
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _close();
      },
      child: Scaffold(
        backgroundColor: t.surface,
        body: SafeArea(
          child: landscape
              ? Row(
                  children: [
                    Expanded(child: media),
                    SizedBox(
                      width: 344,
                      child: Column(
                        children: [
                          top,
                          Expanded(
                            child: SingleChildScrollView(
                              reverse: true, // Send stays in reach
                              child: Column(children: controls),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Column(
                  children: [
                    top,
                    Expanded(child: media),
                    ...controls,
                  ],
                ),
        ),
      ),
    );
  }

  Widget _photo(ColorTokens t) => LayoutBuilder(
    builder: (context, box) {
      _area = Size(
        math.max(1, box.maxWidth - 48),
        math.max(1, box.maxHeight - 32),
      );
      final middle = box.biggest.center(Offset.zero);
      final cropping = _tool == 'Crop';
      return ExcludeSemantics(
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) => _down(e, middle),
          onPointerMove: (e) => _move(e, middle),
          onPointerUp: _up,
          onPointerCancel: _up,
          child: ClipRect(
            child: AnimatedBuilder(
              animation: _settle,
              builder: (_, __) => CustomPaint(
                key: const Key('media-editor-photo'),
                size: box.biggest,
                painter: _CropPainter(
                  image: _image!,
                  strokes: _strokes,
                  view: _view,
                  shade: t.surface.withValues(alpha: cropping ? .7 : 1),
                  handles: cropping,
                  grid: cropping && (_fingers.isNotEmpty || _turning),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );

  /// Both panels take the taller one's room, so picking a tool moves nothing.
  Widget _photoTools(BuildContext context) {
    final entry = _cur;
    final ready = _ready && _image != null;
    final crop = ready ? entry.crop : null;
    final ratios = <(String, double?)>[
      ('Free', null),
      ('1:1', 1),
      if (!ready || entry.upright) ...[
        // unseen until it is known
        ('4:5', 4 / 5),
        ('9:16', 9 / 16),
      ] else ...[
        ('5:4', 5 / 4),
        ('16:9', 16 / 9),
      ],
    ];
    bool picked(double? ratio) =>
        crop != null &&
        (ratio == null
            ? crop.ratio == null
            : ((crop.ratio ?? 0) - ratio).abs() < .001);
    final pristine =
        crop == null || crop.ratio == null && crop.isWhole(entry.photo);
    return Column(
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            for (final (tool, icon) in const [
              ('Crop', AppIcons.crop),
              ('Draw', AppIcons.edit),
            ])
              Flexible(
                child: _ToolTab(
                  label: tool,
                  icon: icon,
                  selected: _tool == tool,
                  onTap: () => setState(() {
                    _letGo();
                    entry.tool = tool;
                  }),
                ),
              ),
          ],
        ),
        IndexedStack(
          index: _tool == 'Crop' ? 0 : 1,
          alignment: Alignment.center,
          children: [
            Column(
              children: [
                StraightenDial(
                  degrees: (crop?.angle ?? 0) * 180 / math.pi,
                  onChanged: ready ? _straighten : null,
                  onActive: (on) => setState(() => _turning = on),
                ),
                Visibility.maintain(
                  visible: ready,
                  child: _SideScroll(
                    children: [
                      for (final (name, ratio) in ratios)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: Semantics(
                            button: true,
                            selected: picked(ratio),
                            label: name == 'Free' ? 'Free shape' : name,
                            excludeSemantics: true,
                            onTap: ready ? () => _pickRatio(ratio) : null,
                            child: AppChip(
                              selected: picked(ratio),
                              onTap: () {
                                if (ready) _pickRatio(ratio);
                              },
                              child: Text(name),
                            ),
                          ),
                        ),
                      TextButton(
                        onPressed: pristine
                            ? null
                            : () => _setCrop(MediaCrop.whole(entry.photo)),
                        child: const Text('Reset'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SideScroll(
                  children: [
                    for (var i = 0; i < drawColors.length; i++)
                      _ColorDot(
                        name: colorNames[i],
                        color: drawColors[i],
                        selected: i == _colorIndex,
                        onTap: () => setState(() => entry.colorIndex = i),
                      ),
                  ],
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    TextButton(
                      onPressed: _strokes.isEmpty
                          ? null
                          : () => setState(_strokes.removeLast),
                      child: const Text('Undo'),
                    ),
                    TextButton(
                      onPressed: _strokes.isEmpty
                          ? null
                          : () => setState(_strokes.clear),
                      child: const Text('Clear'),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

// shortcut: a photo is edited at 4096 px at most, so a 64 MP one doesn't fill
// the memory. High quality sends 2560, so only a deep crop could show it.
ui.TargetImageSize _editSize(int w, int h) {
  final over = math.max(w, h) / 4096;
  return over <= 1
      ? ui.TargetImageSize(width: w, height: h)
      : ui.TargetImageSize(width: w ~/ over, height: h ~/ over);
}

/// A row that sits in the middle, and scrolls when large text needs more room.
class _SideScroll extends StatelessWidget {
  const _SideScroll({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: math.max(0, box.maxWidth - 24),
          minHeight: 48,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: children,
        ),
      ),
    ),
  );
}

class _ToolTab extends StatelessWidget {
  const _ToolTab({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final color = selected ? t.ink : t.inkSoft;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(WarmPopTokens.radiusSm),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48, minWidth: 96),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          // The line is always there, only its colour changes.
          foregroundDecoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? t.accent : t.accent.withValues(alpha: 0),
                width: 2,
              ),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: color),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppType.subheadline,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ColorDot extends StatelessWidget {
  const _ColorDot({
    required this.name,
    required this.color,
    required this.selected,
    required this.onTap,
  });
  final String name;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: name,
    isSelected: selected,
    onPressed: onTap,
    icon: Container(
      width: 28,
      height: 28,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          width: 2,
          color: selected
              ? context.t.accent
              : context.t.accent.withValues(alpha: 0),
        ),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(color: context.t.line),
        ),
      ),
    ),
  );
}

/// Turns the photo a little: the ruler moves with the finger, 6 dp a degree.
class StraightenDial extends StatefulWidget {
  const StraightenDial({
    super.key,
    required this.degrees,
    required this.onChanged,
    required this.onActive,
  });
  final double degrees;
  final ValueChanged<double>? onChanged;
  final ValueChanged<bool> onActive;

  static const step = 6.0;

  @override
  State<StraightenDial> createState() => _StraightenDialState();
}

class _StraightenDialState extends State<StraightenDial> {
  double _raw = 0;

  static String _name(double d) =>
      '${d.round()} ${d.round().abs() == 1 ? 'degree' : 'degrees'}';

  void _set(double degrees) {
    final next = degrees.clamp(-kMaxStraighten, kMaxStraighten);
    // Level is easy to hit, and can be felt.
    final snapped = next.abs() < .8 ? 0.0 : next;
    if (snapped == widget.degrees) return;
    if (snapped == 0) appHaptic(HapticsType.light);
    widget.onChanged!(snapped);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final d = widget.degrees;
    final on = widget.onChanged != null;
    double near(double by) =>
        (d.roundToDouble() + by).clamp(-kMaxStraighten, kMaxStraighten);
    return Semantics(
      slider: true,
      label: 'Straighten',
      value: _name(d),
      increasedValue: _name(near(1)),
      decreasedValue: _name(near(-1)),
      onIncrease: on ? () => _set(near(1)) : null,
      onDecrease: on ? () => _set(near(-1)) : null,
      child: ExcludeSemantics(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: !on
              ? null
              : (_) {
                  _raw = d;
                  widget.onActive(true);
                },
          onHorizontalDragUpdate: !on
              ? null
              : (e) {
                  _raw = (_raw - e.delta.dx / StraightenDial.step).clamp(
                    -kMaxStraighten,
                    kMaxStraighten,
                  );
                  _set(_raw);
                },
          onHorizontalDragEnd: !on ? null : (_) => widget.onActive(false),
          onHorizontalDragCancel: !on ? null : () => widget.onActive(false),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(
              children: [
                Text(
                  '${d.round() < 0 ? '−' : ''}${d.round().abs()}°',
                  style: TextStyle(
                    fontSize: AppType.footnote,
                    height: 18 / AppType.footnote,
                    fontWeight: FontWeight.w600,
                    color: t.ink,
                    fontFeatures: const [ui.FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 4),
                CustomPaint(
                  size: const Size(double.infinity, 24),
                  painter: _RulerPainter(d, t.inkSoft, t.accent),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RulerPainter extends CustomPainter {
  const _RulerPainter(this.degrees, this.tick, this.mark);
  final double degrees;
  final Color tick;
  final Color mark;

  @override
  void paint(Canvas canvas, Size size) {
    final middle = size.width / 2;
    final reach = math.min(middle - 16, 170.0);
    for (var i = -kMaxStraighten.toInt(); i <= kMaxStraighten; i += 3) {
      final x = (i - degrees) * StraightenDial.step;
      if (x.abs() > reach) continue;
      final long = i % 15 == 0;
      canvas.drawLine(
        Offset(middle + x, size.height),
        Offset(middle + x, size.height - (long ? 14 : 8)),
        Paint()
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..color = tick.withValues(
            alpha: tick.a * (1 - (x.abs() / reach) * .85) * (long ? 1 : .6),
          ),
      );
    }
    canvas.drawLine(
      Offset(middle, size.height),
      Offset(middle, 0),
      Paint()
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round
        ..color = mark,
    );
  }

  @override
  bool shouldRepaint(_RulerPainter old) =>
      old.degrees != degrees || old.tick != tick || old.mark != mark;
}

/// A video in the album strip: its picture under a play sign, or the camera
/// icon until there is one.
class _VideoStripThumb extends StatelessWidget {
  const _VideoStripThumb({
    super.key,
    required this.path,
    required this.picture,
  });

  final String path;
  final Future<Uint8List?>? picture;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final icon = ColoredBox(
      color: t.surface2,
      child: Icon(AppIcons.video, color: t.inkSoft),
    );
    return FutureBuilder<Uint8List?>(
      future: picture,
      builder: (_, snapshot) {
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) return icon;
        return Stack(
          fit: StackFit.expand,
          children: [
            Image.memory(
              bytes,
              key: ValueKey('strip-thumb-$path'),
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => icon,
            ),
            Center(
              child: Container(
                width: 24,
                height: 24,
                // The same disc as Remove.
                decoration: BoxDecoration(
                  color: t.bg.withValues(alpha: .6),
                  shape: BoxShape.circle,
                ),
                child: Icon(AppIcons.play, color: t.ink, size: 16),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _CropPainter extends CustomPainter {
  const _CropPainter({
    required this.image,
    required this.strokes,
    required this.view,
    required this.shade,
    required this.handles,
    required this.grid,
  });
  final ui.Image image;
  final List<MediaStroke> strokes;
  final CropView view;
  final Color shade;
  final bool handles;
  final bool grid;

  @override
  void paint(Canvas canvas, Size size) {
    final middle = size.center(Offset.zero);
    canvas
      ..save()
      ..translate(middle.dx, middle.dy)
      ..rotate(view.angle)
      ..scale(view.zoom)
      ..translate(-view.centre.dx, -view.centre.dy);
    paintMediaPhoto(canvas, image, strokes);
    canvas.restore();

    final f = view.frame.shift(middle);
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(Offset.zero & size)
        ..addRect(f),
      Paint()..color = shade,
    );
    if (!handles) return;
    final light = Paint()
      ..style = PaintingStyle.stroke
      ..color = WarmPopTokens.inkDark;
    if (grid) {
      final thin = Paint()..color = light.color.withValues(alpha: .5);
      for (final i in const [1, 2]) {
        final x = f.left + f.width * i / 3, y = f.top + f.height * i / 3;
        canvas
          ..drawLine(Offset(x, f.top), Offset(x, f.bottom), thin)
          ..drawLine(Offset(f.left, y), Offset(f.right, y), thin);
      }
    }
    final corners = Path();
    const arm = 20.0;
    for (final (x, y) in [
      (f.left, f.top), (f.right, f.top), (f.left, f.bottom), //
      (f.right, f.bottom),
    ]) {
      final dx = x == f.left ? arm : -arm, dy = y == f.top ? arm : -arm;
      corners
        ..moveTo(x + dx, y)
        ..lineTo(x, y)
        ..lineTo(x, y + dy);
    }
    // Dark under light, so they show on a white photo too.
    final dark = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..color = WarmPopTokens.shadowDark.withValues(alpha: .55);
    canvas
      ..drawRect(f, dark..strokeWidth = 2.5)
      ..drawRect(f, light..strokeWidth = 1)
      ..drawPath(corners, dark..strokeWidth = 6)
      ..drawPath(
        corners,
        light
          ..strokeWidth = 3.5
          ..strokeCap = StrokeCap.round,
      );
  }

  @override
  // The stroke lists are edited in place, so an identity check never sees a
  // new stroke, an Undo or a Clear.
  bool shouldRepaint(_CropPainter old) => true;
}

class _AccessibleTrim extends StatelessWidget {
  const _AccessibleTrim({
    required this.range,
    required this.max,
    required this.time,
    required this.changed,
  });
  final RangeValues range;
  final double max;
  final String Function(double) time;
  final ValueChanged<RangeValues> changed;
  @override
  Widget build(BuildContext context) => RangeSlider(
    values: range,
    min: 0,
    max: max,
    divisions: max.round(),
    semanticFormatterCallback: (value) => value == range.start
        ? 'Trim start ${time(value)}'
        : 'Trim end ${time(value)}',
    labels: RangeLabels(time(range.start), time(range.end)),
    onChanged: changed,
  );
}
