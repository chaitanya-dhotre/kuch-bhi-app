import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/app_strings.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_type.dart';
import '../../core/theme/tokens.dart';
import '../../core/widgets/change_motion.dart';
import '../../infrastructure/offline/connectivity_signal.dart';
import '../chat/providers/outbox_status_provider.dart';
import 'capy_face.dart';
import 'chat_capy_state.dart';

/// E1 / I1, the yuzu bath: the offline banner on Home. A chat has the same
/// phases on its capybara (`ChatCapybara`).
enum BathPhase { hidden, offline, sending, done }

/// Banner state machine (spec §E1). Timers (10 s cap, the "All sent." beat)
/// live in the widget; this is only the data-driven part.
BathPhase nextBathPhase(
  BathPhase phase, {
  required bool online,
  required int queued,
}) {
  if (!online) return BathPhase.offline;
  return switch (phase) {
    BathPhase.offline => queued > 0 ? BathPhase.sending : BathPhase.hidden,
    BathPhase.sending => queued == 0 ? BathPhase.done : BathPhase.sending,
    _ => phase,
  };
}

/// After reconnecting, the banner leaves after this whatever the count, so a
/// stuck or failed op never pins it.
const kBathSendingCap = Duration(seconds: 10);
const kBathDoneHold = Duration(seconds: 2);

List<String> bathCopy(BathPhase phase, int queued) => switch (phase) {
  // C3: with nothing waiting it promises nothing about messages.
  BathPhase.offline =>
    queued > 0 ? [kOfflineSendCopy, '$queued waiting'] : [kOfflineIdleCopy],
  BathPhase.sending => ['Back online, sending $queued…'],
  BathPhase.done => ['All sent.'],
  BathPhase.hidden => const [],
};

class OfflineBathBanner extends ConsumerStatefulWidget {
  const OfflineBathBanner({
    super.key,
    required this.onRetry,
    this.padding = EdgeInsets.zero,
    this.tapToRetry = false,
  });

  final VoidCallback onRetry;
  final EdgeInsets padding;

  /// The whole banner is a Retry target (Home).
  final bool tapToRetry;

  @override
  ConsumerState<OfflineBathBanner> createState() => _OfflineBathBannerState();
}

class _OfflineBathBannerState extends ConsumerState<OfflineBathBanner> {
  late BathPhase _phase;
  Timer? _timer;

  bool get _online => ref.read(isOnlineProvider).valueOrNull ?? true;
  int get _queued => ref.read(queuedCountProvider).valueOrNull ?? 0;

  @override
  void initState() {
    super.initState();
    _phase = _online ? BathPhase.hidden : BathPhase.offline;
  }

  void _apply() {
    // Hidden ignores the count, and reading it there would open the stream.
    final queued = _phase == BathPhase.hidden ? 0 : _queued;
    final next = nextBathPhase(_phase, online: _online, queued: queued);
    if (next == _phase) return;
    _timer?.cancel();
    if (next == BathPhase.sending) {
      _timer = Timer(kBathSendingCap, () => _to(BathPhase.hidden));
    } else if (next == BathPhase.done) {
      _timer = Timer(kBathDoneHold, () => _to(BathPhase.hidden));
    }
    setState(() => _phase = next);
  }

  void _to(BathPhase phase) {
    if (mounted) setState(() => _phase = phase);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(isOnlineProvider, (_, __) => _apply());
    if (_phase == BathPhase.hidden) return _switch(context, null);
    ref.listen(queuedCountProvider, (_, __) => _apply());
    var queued = ref.watch(queuedCountProvider).valueOrNull ?? 0;
    if (_phase == BathPhase.offline) {
      // Uploads show their own progress once online, so only here.
      queued += ref.watch(mediaWaitingProvider).valueOrNull ?? 0;
      if (queued == 0) return _switch(context, _idleLine(context), idle: true);
    }
    return _switch(context, _banner(context, queued));
  }

  Widget _switch(BuildContext context, Widget? banner, {bool idle = false}) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    final switcher = AnimatedSwitcher(
      duration: reduced ? Duration.zero : WarmPopTokens.motionBase,
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.topCenter,
        children: [...previous, if (current != null) current],
      ),
      child: banner == null
          ? const SizedBox.shrink(key: ValueKey('bath-hidden'))
          : Padding(
              key: ValueKey(idle ? 'offline-idle' : 'offline-bath'),
              padding: widget.padding,
              child: banner,
            ),
    );
    // The height glides, so the list under it never snaps. Not with a zero
    // duration: AnimatedSize then finishes inside layout, which throws.
    if (reduced) return switcher;
    return AnimatedSize(
      duration: WarmPopTokens.motionBase,
      curve: WarmPopTokens.curveMove,
      alignment: Alignment.topCenter,
      child: switcher,
    );
  }

  /// C3: offline, nothing waiting.
  Widget _idleLine(BuildContext context) {
    final t = context.t;
    final line = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(AppIcons.offline, size: 14, color: t.inkSoft),
        const SizedBox(width: 6),
        Text(
          kOfflineIdleCopy,
          style: TextStyle(fontSize: AppType.caption1, height: 18 / AppType.caption1, color: t.inkSoft),
        ),
      ],
    );
    return Semantics(
      container: true,
      liveRegion: true,
      label: kOfflineIdleCopy,
      excludeSemantics: true,
      child: Align(
        heightFactor: 1,
        child: line,
      ),
    );
  }

  /// The same face and number as on a chat's capybara.
  Widget _face(int queued) {
    final state = chatCapyState(phase: _phase, waiting: queued);
    final sign = state.sign;
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: 40,
        child: Stack(
          clipBehavior: Clip.none,
          fit: StackFit.expand,
          children: [
            CapyFace(state.face),
            if (sign != null)
              Positioned(
                right: -6,
                bottom: -4,
                child: PopOnChange(value: sign, child: CapySign(sign)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _banner(BuildContext context, int queued) {
    final t = context.t;
    final lines = bathCopy(_phase, queued);
    final radius = BorderRadius.circular(WarmPopTokens.radiusMd);
    final row = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      child: Row(
        children: [
          _face(queued),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(lines.first, style: TextStyle(fontSize: AppType.caption1, color: t.ink)),
                if (lines.length > 1)
                  Text(
                    lines[1],
                    style: TextStyle(
                      fontSize: AppType.caption1,
                      fontWeight: FontWeight.w600,
                      color: t.ink,
                    ),
                  ),
              ],
            ),
          ),
          if (_phase != BathPhase.done)
            TextButton(
              onPressed: widget.onRetry,
              style: TextButton.styleFrom(
                foregroundColor: t.ink,
                minimumSize: const Size(0, 32),
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: const Text('Retry'),
            ),
        ],
      ),
    );
    return Semantics(
      container: true,
      liveRegion: true,
      label: lines.join('. '),
      child: Material(
        color: t.accentSoft,
        shape: RoundedRectangleBorder(borderRadius: radius),
        child: widget.tapToRetry
            ? InkWell(borderRadius: radius, onTap: widget.onRetry, child: row)
            : row,
      ),
    );
  }
}
