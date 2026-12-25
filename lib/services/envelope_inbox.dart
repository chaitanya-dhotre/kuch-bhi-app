import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:pocketbase/pocketbase.dart' show ClientException;

import 'sender_key_service.dart';
import 'session_service.dart';

/// Signal P4 (§4 `envelopes`): fetches this user's direct envelopes at
/// start and on realtime, hands each to its handler by kind, and deletes it
/// once handled: `resend_request` and `resend` (P4), `sender_key` (P5).
class EnvelopeInbox {
  EnvelopeInbox({required this.server, required this.sessions, this.senderKeys});

  final EnvelopeServer server;
  final SessionService sessions;

  /// Signal P5. Without it (P4 tests) `sender_key` envelopes stay put.
  final SenderKeyService? senderKeys;

  Future<void>? _running;
  bool _again = false;
  bool _started = false;
  void Function()? _unsubscribe;

  /// The app is back in front. Android cuts the live connection meanwhile, so
  /// a key that came then waits here, and its messages with it. Does nothing
  /// before the first [run]: until the identity is ready no envelope opens,
  /// and one that doesn't open is deleted.
  Future<void> catchUp() async {
    if (_started) await run();
  }

  /// Single-flight: a call during a run runs once more after it.
  Future<void> run() {
    _started = true;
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
        case 'resend_request' when senderKeys != null && _isKeyRequest(env):
          await senderKeys!.onKeyRequest(env);
        case 'resend_request':
          try {
            await sessions.answerResend(env);
          } on ClientException catch (e) {
            debugPrint('[Inbox] resend answer failed: $e');
            // Offline, or the server is busy: the request stays for the next
            // pass. Deleted, its message waits until the requester's next run.
            final code = e.statusCode;
            if (code == 0 || code == 429 || code >= 500) continue;
          } catch (e) {
            debugPrint('[Inbox] resend answer failed: $e');
          }
        case 'resend':
          await sessions.takeResend(env);
        case 'sender_key' when senderKeys != null:
          try {
            await senderKeys!.take(env);
          } catch (e) {
            debugPrint('[Inbox] sender key failed: $e');
          }
        default:
          continue;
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

  /// A request with an empty `msg`: "start a new sender key" (D5, P5).
  static bool _isKeyRequest(EnvelopeRow env) {
    try {
      final j = jsonDecode(utf8.decode(base64.decode(env.body)));
      return j is Map && j['msg'] == '';
    } catch (_) {
      return false;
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
    _started = false;
    _unsubscribe?.call();
    _unsubscribe = null;
  }
}
