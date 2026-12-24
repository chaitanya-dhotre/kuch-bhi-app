import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../infrastructure/offline/connectivity_signal.dart';

/// A lift or a tunnel shows nothing in a chat.
const kOfflineCountsAfter = Duration(seconds: 2);

/// Whether the phone has been offline long enough to say so in a chat. It
/// lives as long as the app, so going from chat to chat says it only once.
final chatOfflineProvider = NotifierProvider<ChatOffline, bool>(
  ChatOffline.new,
);

class ChatOffline extends Notifier<bool> {
  Timer? _wait;
  bool _said = false;

  /// True the first time it is asked in each stretch offline.
  bool sayOnce() {
    if (_said) return false;
    return _said = true;
  }

  @override
  bool build() {
    ref.onDispose(() => _wait?.cancel());
    ref.listen(isOnlineProvider, (_, next) => _apply(next.valueOrNull ?? true));
    if (ref.read(isOnlineProvider).valueOrNull == false) _start();
    return false;
  }

  void _start() => _wait ??= Timer(kOfflineCountsAfter, () => state = true);

  void _apply(bool online) {
    if (!online) return _start();
    _wait?.cancel();
    _wait = null;
    _said = false;
    state = false;
  }
}
