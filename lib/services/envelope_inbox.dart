import 'dart:async';

import 'package:flutter/foundation.dart';

import 'session_service.dart';

/// Signal P4 (§4 `envelopes`): fetches this user's direct envelopes at
/// start and on realtime, hands each to its handler by kind, and deletes it
/// once handled. P4 handles `resend_request` and `resend`; `sender_key` is
/// P5's and stays on the server until then.
class EnvelopeInbox {
  EnvelopeInbox({required this.server, required this.sessions});

  final EnvelopeServer server;
  final SessionService sessions;

  Future<void>? _running;
  bool _again = false;
  void Function()? _unsubscribe;

  /// Single-flight: a call during a run runs once more after it.
  Future<void> run() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _loop().whenComplete(() => _running = null);
  }

  Future<void> _loop() async {
    do {
      _again = false;
      try {
        await _pass();
      } catch (e) {
        debugPrint('[Inbox] pass failed: $e');
      }
    } while (_again);
  }

  Future<void> _pass() async {
    for (final env in await server.list()) {
      switch (env.kind) {
        case 'resend_request':
          try {
            await sessions.answerResend(env);
          } catch (e) {
            // No bundle, offline: the requester asks again on its next run.
            debugPrint('[Inbox] resend answer failed: $e');
          }
        case 'resend':
          await sessions.takeResend(env);
        default:
          continue; // sender_key: P5
      }
      // Handled once: an envelope that failed to open can't open later
      // (its message key is spent), so it goes either way.
      try {
        await server.delete(env.id);
      } catch (e) {
        debugPrint('[Inbox] delete failed: $e');
      }
    }
  }

  Future<void> watch() async {
    _unsubscribe?.call();
    try {
      _unsubscribe = await server.watchCreates(() => unawaited(run()));
    } catch (e) {
      debugPrint('[Inbox] subscribe failed: $e');
    }
  }

  void stop() {
    _unsubscribe?.call();
    _unsubscribe = null;
  }
}
