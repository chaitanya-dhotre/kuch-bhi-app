import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/crypto/inner_payload.dart';
import '../core/crypto/legacy_crypto.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/content_key_store.dart';
import 'encryption_service.dart';
import 'sender_key_service.dart';
import 'session_service.dart';

/// Reasons a row is not `ready` (signal-protocol.md §3 state table).
abstract final class DecryptReason {
  static const noSession = 'no_session';
  static const invalidPrekey = 'invalid_prekey';
  static const noSenderKey = 'no_sender_key';
  static const chainBehind = 'chain_behind';
  static const noLegacyKey = 'no_legacy_key';
  static const schemeTooNew = 'scheme_too_new';
  static const heldUnverified = 'held_unverified';
  static const untrustedIdentity = 'untrusted_identity';
  static const contentKeyLost = 'content_key_lost';
  static const badPayload = 'bad_payload';
  static const badEnvelope = 'bad_envelope';
  static const badBody = 'bad_body';
  static const belowFloor = 'below_floor';
}

/// The highest scheme this build reads (P5: 0 to 3).
const kMaxReadableScheme = 3;

/// The keys a scheme-1 envelope may open with: the chat key's accepted
/// candidates for version 0 (1:1), or the named group-key version. Empty
/// when this phone doesn't have it yet (`no_legacy_key`).
typedef LegacyKeysFor = Future<List<List<int>>> Function(
    String conversationId, int version);

/// The envelope queue (§3 "Receiving", step 2): opens each envelope ONCE,
/// on the main isolate, in order of (chat, sender, created). One Drift
/// transaction per row stores the content key and media keys, raises the
/// chat floor, and sets the row's state and reason. The decrypt pass then
/// reads the body with the content key as often as needed.
///
/// [run] is called at the end of every ingest commit, at start, and when a
/// key arrives. A call during a run sets a "run again" flag instead of
/// starting a second run.
class EnvelopeQueue {
  EnvelopeQueue({
    required AppDatabase db,
    required ContentKeyStore keys,
    required EncryptionService enc,
    required LegacyKeysFor legacyKeys,
    required int Function() epoch,
    this.onMissingKey,
    this.onReady,
    this.sessions,
    this.senderKeys,
    this.myId,
    this.backupStillBrings,
  })  : _db = db,
        _keys = keys,
        _enc = enc,
        _legacyKeys = legacyKeys,
        _epoch = epoch;

  final AppDatabase _db;
  final ContentKeyStore _keys;
  final EncryptionService _enc;
  final LegacyKeysFor _legacyKeys;
  final int Function() _epoch;

  /// A row waits for a chat or group key: ask for it (group-key fetch).
  final void Function(String conversationId)? onMissingKey;

  /// Rows that just became `ready`: the decrypt pass reads their bodies.
  final void Function(List<String> localIds)? onReady;

  /// Signal P4: scheme-2 rows open through the session service. Without it
  /// (tests of P1 behaviour) scheme 2 waits as `scheme_too_new`.
  final SessionService? sessions;

  /// Signal P5: scheme-3 rows open through sender keys. Without it they
  /// wait as `scheme_too_new`.
  final SenderKeyService? senderKeys;
  final Future<String?> Function()? myId;

  /// After a sign-in, until the history backup is restored: when this phone
  /// signed out. Messages from before that aren't asked for yet.
  final Future<DateTime?> Function()? backupStillBrings;

  Future<void>? _running;
  bool _again = false;

  /// Test seams: completed passes, and transactions opened by them.
  @visibleForTesting
  int passes = 0;
  @visibleForTesting
  int transactions = 0;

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
        debugPrint('[Envelope] pass failed: $e');
      }
    } while (_again);
  }

  Future<void> _pass() async {
    final epoch = _epoch();
    sessions?.holdBefore = await backupStillBrings?.call();
    final rows = await _db.messagesDao.envelopeQueueRows();
    final ready = <String>[];
    final asked = <String>{};
    final me = await myId?.call();
    for (final row in rows) {
      if (epoch != _epoch()) return; // session ended: write nothing more
      if (row.scheme == 2 && sessions != null && !await _keys.has(row.serverId!)) {
        if (await _openScheme2(row, me)) ready.add(row.localId);
        continue;
      }
      if (row.scheme == 3 && senderKeys != null && !await _keys.has(row.serverId!)) {
        if (await _openScheme3(row, me)) ready.add(row.localId);
        continue;
      }
      final verdict = await _open(row);
      if (verdict == null) continue; // unchanged
      if (verdict.reason == DecryptReason.noLegacyKey &&
          asked.add(row.conversationId)) {
        onMissingKey?.call(row.conversationId);
      }
      if (verdict.reason == row.decryptReason &&
          verdict.payload == null &&
          !verdict.duplicate) {
        continue; // same verdict as before: no write, no stream churn
      }
      transactions++;
      await _db.transaction(() async {
        final payload = verdict.payload;
        if (payload != null) {
          final id = row.serverId!;
          await _storeKeys(id, payload);
          await _db.chatFloors.raise(row.conversationId, row.scheme,
              row.createdAt.millisecondsSinceEpoch);
        }
        await _db.messagesDao
            .setDecryptVerdict(row.localId, verdict.state, verdict.reason);
      });
      if (verdict.state == 'ready') ready.add(row.localId);
    }
    passes++;
    if (ready.isNotEmpty) onReady?.call(ready);
  }

  /// §3 step 2 for scheme 2: one transaction saves the session, the seen
  /// base key, the content and media keys, the floor and the row's state.
  /// A row with no session or a spent prekey asks its sender to send again.
  Future<bool> _openScheme2(MessagesTableData row, String? me) async {
    final id = row.serverId!;
    if (row.senderId == me) {
      // My own message from the server with no key here (a restore that
      // didn't bring it back): no session opens a message to myself.
      await _write(row, 'key_missing', DecryptReason.contentKeyLost);
      return false;
    }
    final r = await sessions!.open(row.senderId, row.envelope!, id, row.conversationId,
        commit: (p) async {
      transactions++;
      await _storeKeys(id, p);
      await _db.chatFloors.raise(
          row.conversationId, 2, row.createdAt.millisecondsSinceEpoch);
      await _db.messagesDao.setDecryptVerdict(row.localId, 'ready', null);
      return true;
    });
    if (r.state == 'ready') return true;
    await _write(row, r.state, r.reason);
    if (r.reason == DecryptReason.noSession ||
        r.reason == DecryptReason.invalidPrekey) {
      unawaited(sessions!.requestResend(row.senderId, id, row.conversationId,
          sent: row.createdAt));
    }
    return false;
  }

  /// §3 step 2 for scheme 3: the head, then one transaction for the sender
  /// key, the content and media keys, the floor and the state.
  Future<bool> _openScheme3(MessagesTableData row, String? me) async {
    if (row.senderId == me) {
      await _write(row, 'key_missing', DecryptReason.contentKeyLost);
      return false;
    }
    final r = await senderKeys!.open(row, commit: (p) async {
      transactions++;
      await _storeKeys(row.serverId!, p);
      await _db.chatFloors.raise(row.conversationId, 3, row.createdAt.millisecondsSinceEpoch);
      await _db.messagesDao.setDecryptVerdict(row.localId, 'ready', null);
    });
    if (r.payload != null) return true;
    await _write(row, r.state, r.reason);
    return false;
  }

  Future<void> _write(MessagesTableData row, String state, String? reason) async {
    if (row.decryptState == state && row.decryptReason == reason) return;
    transactions++;
    await _db.messagesDao.setDecryptVerdict(row.localId, state, reason);
  }

  Future<void> _storeKeys(String id, InnerPayload payload) async {
    await _keys.put(id, payload.contentKey);
    for (final m in payload.media) {
      await _keys.putMedia(MediaKey(
        mediaId: m.id,
        messageId: id,
        key: m.key,
        fileNonce: const [], // nonces ride on the message_media row
        fileSha256: m.fileSha256,
        thumbSha256: m.thumbSha256,
      ));
    }
  }

  Future<_Verdict?> _open(MessagesTableData row) async {
    final id = row.serverId!;
    // A row whose id already has a content key: "already have it".
    if (await _keys.has(id)) return const _Verdict.duplicate();
    if (row.scheme > kMaxReadableScheme ||
        (row.scheme == 2 && sessions == null) ||
        (row.scheme == 3 && senderKeys == null)) {
      return const _Verdict('pending', DecryptReason.schemeTooNew);
    }
    if (row.scheme >= 2) {
      return null; // a resend may still bring its key; nothing to write
    }
    final env = row.envelope!;
    final version = LegacyCrypto.envelopeV1Version(env);
    if (version == null) {
      return const _Verdict('failed', DecryptReason.badEnvelope);
    }
    final candidates = await _legacyKeys(row.conversationId, version);
    if (candidates.isEmpty) {
      return const _Verdict('pending', DecryptReason.noLegacyKey);
    }
    List<int>? bytes;
    for (final key in candidates) {
      bytes = await _enc.openEnvelopeV1(env, key, id);
      if (bytes != null) break;
    }
    if (bytes == null) {
      // A 1:1 chat key may still change (a pending pin): wait. A named
      // group-key version that doesn't open is a broken envelope.
      return version == 0
          ? const _Verdict('pending', DecryptReason.noLegacyKey)
          : const _Verdict('failed', DecryptReason.badEnvelope);
    }
    try {
      final payload = InnerPayload.decode(bytes,
          expectId: id, expectChat: row.conversationId);
      return _Verdict('ready', null, payload: payload);
    } on FormatException {
      return const _Verdict('failed', DecryptReason.badPayload);
    }
  }
}

class _Verdict {
  const _Verdict(this.state, this.reason, {this.payload}) : duplicate = false;
  const _Verdict.duplicate()
      : state = 'ready',
        reason = null,
        payload = null,
        duplicate = true;

  final String state;
  final String? reason;
  final InnerPayload? payload;
  final bool duplicate;
}
