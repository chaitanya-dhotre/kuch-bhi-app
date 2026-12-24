// Round 2 D8: tells Android what is still being sent, so SendingService.kt can
// keep the app running after it is left. Android decides whether anything is
// shown: nothing is while the app is on screen.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/constants/app_strings.dart';
import '../data/local/database/app_database.dart';
import '../infrastructure/media/media_preparer.dart' show sendingChannel;
import '../infrastructure/offline/connectivity_signal.dart';
import '../infrastructure/repositories/message_repository_impl.dart';
import 'upload_progress.dart';

class SendingMonitor {
  SendingMonitor({
    required Stream<int> Function() unsent,
    required bool Function() isOnline,
    required Stream<bool> onlineChanges,
    required Stream<String> failures,
    UploadTracker? tracker,
  }) : _watchUnsent = unsent,
       _isOnline = isOnline,
       _tracker = tracker ?? uploadTracker {
    _subs = [
      _watchUnsent().listen(_onUnsent),
      _tracker.events.listen((_) => _look()),
      onlineChanges.listen((_) {
        _giveUp?.cancel();
        _giveUp = null;
        _gaveUp = false;
        _look();
      }),
      failures.listen((_) => _onFailed()),
    ];
  }

  /// A send that waits for the internet, and one that waits for nothing the
  /// app knows of (a short retry): how long it may keep the phone busy.
  static const offlineWait = Duration(minutes: 10);
  static const idleWait = Duration(seconds: 15);

  final Stream<int> Function() _watchUnsent;
  final bool Function() _isOnline;
  final UploadTracker _tracker;
  late final List<StreamSubscription<Object?>> _subs;

  int _unsent = 0;
  int _done = 0; // sent since something was last left to send
  int _failed = 0;
  bool _away = false;
  bool _active = false;
  bool _gaveUp = false;
  Timer? _giveUp;
  Timer? _pause;
  Map<String, Object?>? _told;
  Map<String, Object?>? _next;

  void onAppLeft() => _away = true;

  void onAppSeen() {
    _away = false;
    _failed = 0;
  }

  void _onUnsent(int n) {
    _done += math.max(0, _unsent - n);
    _unsent = n;
    _look();
  }

  void _onFailed() {
    if (!_away) return; // the bubble says so
    _failed++;
    _call('failed', {
      'channel': kSendFailedChannel,
      'title': sendFailedTitle(_failed),
      'text': kSendFailedText,
    });
  }

  void _look() {
    final running = _tracker.running;
    if (_unsent == 0 && running.isEmpty) {
      unawaited(_finish());
      return;
    }
    if (running.isNotEmpty) {
      _giveUp?.cancel();
      _giveUp = null;
      _gaveUp = false;
    } else if (_gaveUp) {
      return;
    }
    final left = math.max(1, _unsent);
    final waiting = running.isEmpty && !_isOnline();
    final part = running.fold(0.0, (sum, t) => sum + t.progress);
    _tell({
      'channel': kSendingChannel,
      'title': waiting ? kSendingOfflineTitle : sendingTitle(left),
      'text': waiting ? sendingOfflineText(left) : null,
      'percent': waiting
          ? null
          : ((_done + part) / (_done + left) * 100).floor().clamp(0, 100),
      'laterTitle': kSendingLaterTitle,
      'laterText': sendingLaterText(left),
    });
    if (running.isEmpty) {
      _giveUp ??= Timer(_isOnline() ? idleWait : offlineWait, () {
        _giveUp = null;
        _gaveUp = true;
        _stop(early: true);
      });
    }
  }

  /// Asks the database once more: the next item's row can be newer than the
  /// last count, and a service stopped in between can't be started again.
  Future<void> _finish() async {
    if (!_active) return;
    final left = await _watchUnsent().first;
    if (left > 0) return _onUnsent(left);
    if (_active && _tracker.running.isEmpty) _stop(early: false);
  }

  void _stop({required bool early}) {
    _giveUp?.cancel();
    _giveUp = null;
    _pause?.cancel();
    _pause = null;
    _active = false;
    _told = _next = null;
    _done = 0;
    _call('stop', {'early': early});
  }

  /// At most twice a second: Android drops faster notification updates.
  void _tell(Map<String, Object?> state) {
    _next = state;
    if (_pause != null || mapEquals(_told, state)) return;
    _active = true;
    _told = state;
    _call('update', state);
    _pause = Timer(const Duration(milliseconds: 500), () {
      _pause = null;
      if (_next case final next?) _tell(next);
    });
  }

  void _call(String method, Map<String, Object?> args) {
    sendingChannel.invokeMethod<void>(method, args).catchError((Object e) {
      debugPrint('[Sending] $method: ${e.runtimeType}');
    });
  }

  void dispose() {
    _giveUp?.cancel();
    _pause?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
  }
}

final sendingMonitorProvider = Provider<SendingMonitor>((ref) {
  final net = ref.read(connectivitySignalProvider);
  final monitor = SendingMonitor(
    unsent: ref.read(appDatabaseProvider).mediaBlobDao.watchUnsentCount,
    isOnline: () => net.isOnline,
    onlineChanges: net.changes,
    failures: ref.read(messageRepositoryProvider).uploadFailures,
  );
  ref.onDispose(monitor.dispose);
  return monitor;
});
