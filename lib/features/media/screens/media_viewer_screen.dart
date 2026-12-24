import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:intl/intl.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/page_motion.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/busy_spinner.dart';
import '../../../services/media_upload_service.dart';
import '../../../domain/entities/conversation.dart';
import '../../../domain/entities/message.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/widgets/expiry_badge.dart';
import '../../chat/widgets/media_retry.dart';
import '../../chat/show_in_chat.dart';
import '../../settings/providers/font_provider.dart';
import '../../share/send_to.dart' show forwardable;
import '../../share/share_target_screen.dart' show forwardWithPicker;
import '../providers/media_viewer_providers.dart';
import 'media_viewer_page.dart';

/// One item in the viewer's pager. A single open is a pager of one.
class MediaViewerItem {
  const MediaViewerItem({
    required this.serverId,
    required this.mediaType,
    this.heroTag,
    this.thumbPath,
    this.senderName,
    this.timestamp,
  });

  final String serverId;
  final String mediaType; // 'image' | 'video'
  final String? heroTag;

  /// D-15: a chat-wide pager has one sender and time per item; null = the
  /// args' (an album is one sender, one time).
  final String? senderName;
  final DateTime? timestamp;

  /// The decrypted thumbnail the caller already shows (poster + Hero).
  final String? thumbPath;
}

/// What the viewer needs to open at once; the full file is loaded inside it.
class MediaViewerArgs {
  const MediaViewerArgs({
    required this.conversationId,
    required this.serverId,
    required this.mediaType,
    required this.senderName,
    required this.timestamp,
    this.heroTag,
    this.thumbPath,
    this.items,
    this.initialIndex = 0,
    this.onReply,
  });

  /// D-10: non-null offers Reply. The viewer sets the chat's reply and
  /// closes, then calls this to close anything between it and the chat.
  final VoidCallback? onReply;

  final String conversationId;
  final String serverId;
  final String mediaType; // 'image' | 'video'
  final String senderName;
  final DateTime timestamp;
  final String? heroTag;

  /// The decrypted thumbnail the caller already shows (poster + Hero).
  final String? thumbPath;

  /// 12.5 E5: the album's items in order. Null = one item (today's viewer).
  final List<MediaViewerItem>? items;
  final int initialIndex;

  List<MediaViewerItem> get allItems => items ??
      [
        MediaViewerItem(
          serverId: serverId,
          mediaType: mediaType,
          heroTag: heroTag,
          thumbPath: thumbPath,
        ),
      ];
}

/// A5: pushes the viewer now, on a see-through route. Never await a load
/// before calling this.
void pushMediaViewer(BuildContext context, MediaViewerArgs args) {
  // The keyboard goes, and stays away: coming back with the viewer, it moved
  // the chat while the photo was flying home.
  FocusManager.instance.primaryFocus?.unfocus();
  Navigator.of(context).push(
    KbPageRoute<void>.photo(builder: (_) => MediaViewerScreen(args: args)),
  );
}

const _window = MethodChannel('kuch_bhi/window');

/// Under the front camera as well. By default Android makes the window that
/// much shorter when the system bars hide, and a centred photo moves.
void _useWholeScreen(bool on) => unawaited(
  _window.invokeMethod<void>('useWholeScreen', on).catchError((Object _) {
    // No channel in Dart-only tests.
  }),
);

/// C10 / 12.5 E5: the fullscreen shell. It owns system UI, chrome auto-hide,
/// the top bar, swipe-down and the pager; each page owns its media.
class MediaViewerScreen extends ConsumerStatefulWidget {
  const MediaViewerScreen({super.key, required this.args});

  final MediaViewerArgs args;

  @override
  ConsumerState<MediaViewerScreen> createState() => _MediaViewerScreenState();
}

class _MediaViewerScreenState extends ConsumerState<MediaViewerScreen>
    with TickerProviderStateMixin {
  late final List<MediaViewerItem> _items = widget.args.allItems;
  late final PageController _pager =
      PageController(initialPage: widget.args.initialIndex);
  late int _index = widget.args.initialIndex.clamp(0, _items.length - 1);

  bool _chrome = true;
  bool _closing = false;
  bool _saving = false;
  bool _sharing = false;
  bool _zoomed = false;
  bool _videoPlaying = false;
  LocalMediaFile? _pageFile;

  /// How far the finger has dragged the media, in dp.
  late final _drag = AnimationController.unbounded(vsync: this);

  /// The way in and out: 0 = in the chat, 1 = open.
  late final Animation<double> _page = ModalRoute.of(context)!.animation!;

  /// The bars come in the second half of the way in, and go with a drag.
  late final Animation<double> _bars = AnimationMin(
    _page.drive(CurveTween(curve: const Interval(.5, 1))),
    _drag.drive(
      Animatable.fromCallback((dy) => (1 - dy.abs() / 90).clamp(0.0, 1.0)),
    ),
  );

  /// The system bars' room. Kept while they are hidden, so ours don't move.
  EdgeInsets _pad = EdgeInsets.zero;
  Orientation? _padFor;

  Timer? _chromeTimer;

  MediaViewerItem get _current => _items[_index];
  bool get _isVideo => _current.mediaType == 'video';

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _useWholeScreen(true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final now = MediaQuery.viewPaddingOf(context);
    final orientation = MediaQuery.orientationOf(context);
    _pad = orientation != _padFor
        ? now
        : EdgeInsets.fromLTRB(
            math.max(_pad.left, now.left),
            math.max(_pad.top, now.top),
            math.max(_pad.right, now.right),
            math.max(_pad.bottom, now.bottom),
          );
    _padFor = orientation;
  }

  @override
  void dispose() {
    _chromeTimer?.cancel();
    _drag.dispose();
    _pager.dispose();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _useWholeScreen(false);
    super.dispose();
  }

  void _setChrome(bool shown) {
    if (shown == _chrome) return;
    SystemChrome.setEnabledSystemUIMode(
        shown ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky);
    setState(() => _chrome = shown);
  }

  void _scheduleChromeHide() {
    _chromeTimer?.cancel();
    if (!_videoPlaying || MediaQuery.accessibleNavigationOf(context)) return;
    _chromeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _videoPlaying) _setChrome(false);
    });
  }

  void _onTap() {
    // B4: under TalkBack the chrome never hides.
    if (MediaQuery.accessibleNavigationOf(context)) return;
    _setChrome(!_chrome);
    if (_chrome) {
      _scheduleChromeHide();
    } else {
      _chromeTimer?.cancel();
    }
  }

  void _onVideoPlayingChanged(bool playing) {
    // Ticks arrive every 100 ms while playing: act on a change only, or the
    // 3 s hide timer restarts forever.
    if (!mounted || playing == _videoPlaying) return;
    _videoPlaying = playing;
    if (playing) {
      _scheduleChromeHide();
    } else {
      _chromeTimer?.cancel();
      _setChrome(true);
    }
  }

  void _onPageChanged(int index) {
    setState(() {
      _index = index;
      _zoomed = false;
      _drag.value = 0;
      _pageFile = null;
      _videoPlaying = false;
    });
    _chromeTimer?.cancel();
    _setChrome(true);
    if (_items.length > 1) {
      final kind = _isVideo ? kMediaRowVideoLabel : kMediaRowPhotoLabel;
      SemanticsService.sendAnnouncement(
        View.of(context),
        '$kind ${index + 1} of ${_items.length}',
        Directionality.of(context),
      );
    }
  }

  /// D-15: TalkBack moves through the pager without a swipe.
  Map<CustomSemanticsAction, VoidCallback> _pageActions() {
    String kind(int i) => _items[i].mediaType == 'video' ? 'video' : 'photo';
    void go(int i) => _pager.jumpToPage(i);
    return {
      if (_index < _items.length - 1)
        CustomSemanticsAction(label: 'Next ${kind(_index + 1)}'): () =>
            go(_index + 1),
      if (_index > 0)
        CustomSemanticsAction(label: 'Previous ${kind(_index - 1)}'): () =>
            go(_index - 1),
    };
  }

  int _fingers = 0;

  /// Two fingers are on a photo: they zoom. Paging and drag-to-close each
  /// listen for one finger and claim a touch after less than half the zoom's
  /// distance, so they step aside, as they do while zoomed.
  bool _pinching = false;

  void _onFingers(int change) {
    _fingers = math.max(0, _fingers + change);
    // Halfway to the next page the swipe goes on, or it would stop there.
    final pinching =
        _fingers > 1 &&
        !_isVideo &&
        (_pager.page! - _index).abs() < .001;
    if (pinching == _pinching) return;
    setState(() => _pinching = pinching);
    if (pinching && _drag.value != 0) _backToRest();
  }

  void _onDragUpdate(double dy) => _drag.value += dy;

  void _onDragEnd(DragEndDetails d) {
    final speed = d.primaryVelocity ?? 0;
    final flick = speed.abs() > 600;
    // Thrown back towards the middle: it stays.
    final back = flick && speed.sign != _drag.value.sign;
    if (!back && (flick || _drag.value.abs() > 120)) {
      if (ModalRoute.of(context) case final KbPageRoute<dynamic> route) {
        route.leaveAt(speed / MediaQuery.sizeOf(context).height);
      }
      Navigator.of(context).pop();
      return;
    }
    _backToRest(speed);
  }

  void _backToRest([double speed = 0]) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _drag.value = 0;
      return;
    }
    _drag.animateWith(
      SpringSimulation(WarmPopTokens.springDrag, _drag.value, 0, speed),
    );
  }

  Future<void> _save(BuildContext context, LocalMediaFile file) async {
    if (_saving) return;
    setState(() => _saving = true);
    var message = 'Saved to gallery';
    var error = true;
    try {
      final saved = await ref
          .read(mediaActionsProvider)
          .save(file.file.path, video: _isVideo);
      if (saved) {
        error = false;
      } else {
        message = 'Allow photo access in Settings to save.';
      }
    } on GalException catch (e) {
      debugPrint('[MediaViewer] save failed: $e');
      message = switch (e.type) {
        GalExceptionType.accessDenied => 'Allow photo access in Settings to save.',
        GalExceptionType.notEnoughSpace => 'Not enough space to save.',
        _ => kSaveFailedCopy,
      };
    } catch (e) {
      debugPrint('[MediaViewer] save failed: $e');
      message = kSaveFailedCopy;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (context.mounted) showToast(context, message, error: error);
  }

  Future<void> _share(BuildContext context, LocalMediaFile file) async {
    if (_sharing) return;
    setState(() => _sharing = true);
    var failed = false;
    try {
      // A dismissed share sheet returns normally; it is not an error.
      await ref.read(mediaActionsProvider).share(file.file.path);
    } catch (e) {
      debugPrint('[MediaViewer] share failed: $e');
      failed = true;
    }
    if (!mounted) return;
    setState(() => _sharing = false);
    if (failed && context.mounted) {
      showToast(context, "Couldn't share.", error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final font = ref.watch(fontFamilyProvider).valueOrNull?.fontFamily;
    // B1: black in every app theme.
    return Theme(
      data: warmPopDark(amoled: true, fontFamily: font),
      child: Builder(builder: _build),
    );
  }

  /// The chat row behind the current item, when the chat's rows are here.
  Message? _messageOf(List<Message>? rows) {
    final id = _current.serverId;
    return rows
        ?.where((m) => m.serverId == id || m.localId == id)
        .firstOrNull;
  }

  /// D-10: closes the viewer and shows [m] in its chat. A chat already open
  /// under the viewer takes the jump and pops back to itself; otherwise
  /// (Media & docs from Home's group info) the chat is opened at it.
  void _showInChat(Message m, Conversation conv) =>
      showInChat(context, ref, conv, messageId: m.localId, close: true);

  void _reply(Message m) {
    ref.read(replyProvider(widget.args.conversationId).notifier).state = m;
    final after = widget.args.onReply!;
    Navigator.of(context).pop();
    after();
  }

  Widget _build(BuildContext context) {
    final t = context.t;
    final still = MediaQuery.disableAnimationsOf(context);
    final shown = _chrome || MediaQuery.accessibleNavigationOf(context);
    final clear = t.bg.withValues(alpha: 0);
    final message = _messageOf(
      ref.watch(messagesProvider(widget.args.conversationId)).valueOrNull,
    );
    // Watched so the chat is at hand when the sender line is tapped.
    final conv = ref
        .watch(conversationStreamProvider(widget.args.conversationId))
        .valueOrNull;
    final VoidCallback? showInChat = message == null || conv == null
        ? null
        : () => _showInChat(message, conv);
    final canReply = message != null && widget.args.onReply != null;
    final canForward = message != null && forwardable(message);
    // D-10: one fixed height whatever the item, so the scrubber never jumps.
    final actionsHeight = canReply || canForward
        ? MediaQuery.textScalerOf(context).scale(20) + 36 + _pad.bottom
        : 0.0;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      // [this.context] has the app's own theme.
      value: systemBarsFor(
        _closing ? Theme.of(this.context).brightness : Brightness.dark,
      ),
      child: PopScope(
        // Now, not when the flight has landed.
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) return;
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
          setState(() => _closing = true);
        },
        child: Scaffold(
        backgroundColor: clear,
        // The keyboard is still leaving when the photo is on its way in.
        resizeToAvoidBottomInset: false,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // C3: the ground fades as the media is dragged away.
            AnimatedBuilder(
              animation: Listenable.merge([_page, _drag]),
              builder: (_, _) => ColoredBox(
                color: t.bg.withValues(
                  alpha:
                      _page.value.clamp(0, 1) *
                      (1 - _drag.value.abs() / 300).clamp(0.3, 1.0),
                ),
              ),
            ),
            AnimatedBuilder(
              animation: _drag,
              builder: (context, child) => Transform.translate(
                offset: Offset(0, _drag.value),
                // A little smaller under the finger, so it reads as held.
                child: Transform.scale(
                  scale:
                      1 -
                      .25 *
                          (_drag.value.abs() / MediaQuery.sizeOf(context).height)
                              .clamp(0, 1),
                  child: child,
                ),
              ),
              // What doesn't fly, fades: a photo with no tile to go to.
              child: FadeTransition(
              opacity: _page,
              child: Semantics(
                customSemanticsActions: _pageActions(),
                child: Listener(
                onPointerDown: (_) => _onFingers(1),
                onPointerUp: (_) => _onFingers(-1),
                onPointerCancel: (_) => _onFingers(-1),
                child: PageView.builder(
                controller: _pager,
                // E6: paging only at fit; a zoomed photo owns horizontal
                // drags for panning.
                physics: _zoomed || _pinching
                    ? const NeverScrollableScrollPhysics()
                    : const PageScrollPhysics(),
                onPageChanged: _onPageChanged,
                itemCount: _items.length,
                itemBuilder: (context, i) {
                  final item = _items[i];
                  return MediaViewerPage(
                    key: ValueKey(item.serverId),
                    conversationId: widget.args.conversationId,
                    serverId: item.serverId,
                    mediaType: item.mediaType,
                    senderName: item.senderName ?? widget.args.senderName,
                    timestamp: item.timestamp ?? widget.args.timestamp,
                    heroTag: item.heroTag ?? mediaHeroTag(item.serverId),
                    thumbPath: item.thumbPath,
                    bars: _bars,
                    pad: _pad,
                    bottomInset: actionsHeight,
                    active: i == _index,
                    chromeShown: shown,
                    onTap: _onTap,
                    onDragUpdate: _pinching ? null : _onDragUpdate,
                    onDragEnd: _pinching ? null : _onDragEnd,
                    onZoomChanged: (zoomed) {
                      if (zoomed != _zoomed) setState(() => _zoomed = zoomed);
                    },
                    onVideoPlayingChanged: _onVideoPlayingChanged,
                    onPausePressed: () {
                      _chromeTimer?.cancel();
                      _setChrome(true);
                    },
                    onPlayPressed: _scheduleChromeHide,
                    onFileChanged: (file) {
                      if (!mounted || i != _index) return;
                      if (identical(file, _pageFile)) return;
                      setState(() => _pageFile = file);
                    },
                  );
                },
              ),
              ),
              ),
              ),
            ),
            _chromeLayer(
              shown,
              still,
              Align(
                alignment: Alignment.topCenter,
                child: _bar(context, _pageFile, showInChat),
              ),
            ),
            if (actionsHeight > 0)
              _chromeLayer(
                shown,
                still,
                Align(
                  alignment: Alignment.bottomCenter,
                  child: _actions(
                    context,
                    message!,
                    canReply: canReply,
                    canForward: canForward,
                  ),
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }

  String get _senderName => _current.senderName ?? widget.args.senderName;

  String get _date => DateFormat('d MMM y · HH:mm')
      .format((_current.timestamp ?? widget.args.timestamp).toLocal());

  Widget _chromeLayer(bool shown, bool still, Widget child) => FadeTransition(
        opacity: _bars,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: still ? Duration.zero : WarmPopTokens.motionFast,
          child: IgnorePointer(
            ignoring: !shown,
            child: ExcludeSemantics(excluding: !shown, child: child),
          ),
        ),
      );

  Widget _bar(
    BuildContext context,
    LocalMediaFile? file,
    VoidCallback? showInChat,
  ) {
    final t = context.t;
    final expiry = file == null ? null : viewerExpiryLabel(file.expiresAt);
    // D-15: drawn "3 / 41", read "3 of 41".
    final counter =
        _items.length > 1 ? '${_index + 1} / ${_items.length}' : null;
    return ColoredBox(
      // B3: flat 64% scrim, no gradient (C1).
      color: t.bg.withValues(alpha: .64),
      child: Padding(
        padding: _pad.copyWith(bottom: 0),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Close',
                color: t.ink,
                onPressed: () => Navigator.of(context).maybePop(),
                icon: const Icon(AppIcons.close),
              ),
              const SizedBox(width: 4),
              Expanded(
                // D-10: the sender line taps to show the message in chat.
                child: Semantics(
                  button: showInChat != null,
                  onTapHint: showInChat == null ? null : 'Show in chat',
                  child: InkWell(
                    key: const ValueKey('viewer-show-in-chat'),
                    onTap: showInChat,
                    borderRadius:
                        BorderRadius.circular(WarmPopTokens.radiusSm),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  _senderName,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .titleMedium
                                      ?.copyWith(height: 22 / 16, color: t.ink),
                                ),
                              ),
                              if (counter != null) ...[
                                const SizedBox(width: 8),
                                Text(
                                  counter,
                                  semanticsLabel:
                                      '${_index + 1} of ${_items.length}',
                                  maxLines: 1,
                                  style: _caption(context)?.copyWith(
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                          Text(
                            _date,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _caption(context),
                          ),
                          if (expiry != null)
                            Text(
                              expiry,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _caption(context),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              // B5: actions only once the full file is here.
              if (file != null) ...[
                IconButton(
                  tooltip: 'Share',
                  color: t.ink,
                  onPressed: () => _share(context, file),
                  icon: _sharing
                      ? const BusySpinner(size: 24)
                      : const Icon(AppIcons.share),
                ),
                IconButton(
                  tooltip: 'Save to gallery',
                  color: t.ink,
                  onPressed: () => _save(context, file),
                  icon: _saving
                      ? const BusySpinner(size: 24)
                      : const Icon(AppIcons.save),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// D-10: labelled Reply and Forward under the media (Google Photos).
  Widget _actions(
    BuildContext context,
    Message message, {
    required bool canReply,
    required bool canForward,
  }) {
    final t = context.t;
    Widget action(IconData icon, String label, VoidCallback onPressed) =>
        Expanded(
          child: TextButton.icon(
            style: TextButton.styleFrom(
              foregroundColor: t.ink,
              minimumSize: const Size(48, 48),
            ),
            onPressed: onPressed,
            icon: Icon(icon),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        );
    return ColoredBox(
      color: t.bg.withValues(alpha: .64),
      child: Padding(
        padding: _pad.copyWith(top: 0),
        child: SizedBox(
          height: MediaQuery.textScalerOf(context).scale(20) + 36,
          child: Row(
            children: [
              if (canReply)
                action(AppIcons.reply, 'Reply', () => _reply(message)),
              if (canForward)
                action(
                  AppIcons.forward,
                  'Forward',
                  () => forwardWithPicker(context, [message]),
                ),
            ],
          ),
        ),
      ),
    );
  }

  TextStyle? _caption(BuildContext context) => Theme.of(context)
      .textTheme
      .bodySmall
      ?.copyWith(height: 18 / 13, color: context.t.ink);
}
