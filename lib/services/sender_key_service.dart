import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart';

import '../core/crypto/inner_payload.dart';
import '../core/crypto/kb_crypto.dart';
import '../core/utils/serial_per_key.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/signal_store.dart';
import 'envelope_queue.dart' show DecryptReason;
import 'group_chain_service.dart';
import 'session_service.dart';

/// A new sender key after 7 days or 100 messages (D-15).
const senderKeyMaxAge = Duration(days: 7);
const senderKeyMaxMessages = 100;

/// Set by the sign-out wipe: the next start asks every group for new
/// sender keys (D5).
const kP5AskAfterSignIn = 'p5_ask_after_signin';

/// `no_sender_key` waits this long for the envelope before asking (§9).
const noSenderKeyWait = Duration(minutes: 2);

/// What opening one scheme-3 row gave.
class GroupOpen {
  const GroupOpen.ok(this.payload) : state = 'ready', reason = null;
  const GroupOpen.not(this.state, this.reason) : payload = null;
  final InnerPayload? payload;
  final String state;
  final String? reason;
}

/// Signal P5 (§9 "Sender keys"): this phone's sender key per group, the
/// handover of each new one through `sender_key` direct envelopes, and
/// group messages at scheme 3. One [SerialPerKey] slot per group.
class SenderKeyService {
  SenderKeyService({
    required this.db,
    required this.signal,
    required this.sessions,
    required this.chain,
    required Future<String?> Function() myId,
    int Function()? nowMs,
  }) : _myId = myId,
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final AppDatabase db;
  final SignalStore signal;
  final SessionService sessions;
  final GroupChainService chain;
  final Future<String?> Function() _myId;
  final int Function() _nowMs;

  final slots = SerialPerKey();
  KbCrypto get _crypto => sessions.identity.crypto;

  /// A sender key arrived: re-run the envelope queue.
  void Function()? onKeyArrived;

  /// Groups whose head was ahead of this phone's: fetch before sending.
  final _behind = <String>{};

  void start() => chain.onChainChanged = _onChainChanged;

  void stop() {
    if (chain.onChainChanged == _onChainChanged) chain.onChainChanged = null;
  }

  // ── Rotation triggers (§9) ──

  /// Any accept, removal, leave or member key change starts a new sender
  /// key; a member who left, was removed or changed keys loses their old
  /// sender keys here, so their messages under older ids are refused.
  /// [before] is the chain this phone had stored, so a restart loses no
  /// trigger.
  Future<void> _onChainChanged(String conversation, ChainState before, ChainState now) async {
    if (!before.hasChain) return; // the first step: nothing sent under an older key
    var rotate = false;
    for (final e in before.members.entries) {
      final m = now.members[e.key];
      if (m == null || m.ik != e.value.ik) {
        rotate = true;
        await dropSender(conversation, e.key);
      }
    }
    if (now.members.keys.any((u) => !before.members.containsKey(u))) rotate = true;
    if (rotate) await newSenderKey(conversation);
  }

  /// The next group message starts a new sender key.
  Future<void> newSenderKey(String conversation) async {
    final me = await _myId();
    if (me == null) return;
    await db.customStatement(
      'UPDATE sig_sender_keys SET is_current = 0 WHERE conversation = ? AND sender = ? AND is_own = 1',
      [conversation, me],
    );
  }

  Future<void> dropSender(String conversation, String sender) => db.customStatement(
    'DELETE FROM sig_sender_keys WHERE conversation = ? AND sender = ?',
    [conversation, sender],
  );

  // ── Sending ──

  Future<({String dist, Uint8List record, int created, int count})?> _current(
      String conversation, String me) async {
    final r = await db.customSelect(
      'SELECT distribution_id, created_at, msg_count FROM sig_sender_keys WHERE conversation = ? '
      'AND sender = ? AND is_own = 1 AND is_current = 1 ORDER BY created_at DESC LIMIT 1',
      variables: [Variable.withString(conversation), Variable.withString(me)],
    ).getSingleOrNull();
    if (r == null) return null;
    final dist = r.read<String>('distribution_id');
    final rec = await signal.getSenderKey(conversation, me, dist);
    if (rec == null) return null;
    return (dist: dist, record: rec, created: r.read<int>('created_at'), count: r.read<int>('msg_count'));
  }

  static String _distHex(Uint8List d) => d.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  static Uint8List _distBytes(String hex) =>
      Uint8List.fromList([for (var i = 0; i < 32; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);

  String _sentKey(String conversation) => 'sk_sent_$conversation';

  /// Seals [payload] (payload v1 with the head) for [conversation] at
  /// scheme 3. Makes a new sender key when one is due and hands it to every
  /// recipient the chain lists, BEFORE the message (§9). Throws
  /// [StateError] while a recipient can't get it yet: the drain then keeps
  /// the message queued.
  Future<String> seal(String conversation, List<int> payload) =>
      slots.run(conversation, () async {
        final me = await _myId();
        if (me == null) throw StateError('signed out');
        var v = await chain.view(conversation);
        // A member row the chain doesn't list yet (an accept this phone
        // hasn't fetched: the live update can be missed) or a head ahead of
        // ours: fetch first, or the new member gets no key (device check
        // 2026-12-18). A row with no valid step keeps this true, so such a
        // group fetches on every send: that costs one request, and it stays
        // safe.
        final rows = await db.conversationsDao.getMembersForConversation(conversation);
        final local = {for (final m in rows) if (m.role != 'left') m.userId};
        if (_behind.remove(conversation) || !setEquals(local, v.state.members.keys.toSet())) {
          v = await chain.sync(conversation);
        }
        if (v.state.fork) throw StateError('fork: sending paused');
        if (!v.state.isMember(me)) throw StateError('not a member');
        var cur = await _current(conversation, me);
        final now = _nowMs();
        if (cur == null ||
            now - cur.created > senderKeyMaxAge.inMilliseconds ||
            cur.count >= senderKeyMaxMessages) {
          await newSenderKey(conversation);
          final d = Uint8List.fromList(List.generate(16, (_) => Random.secure().nextInt(256)));
          final n = _crypto.senderKeyNew(me, d);
          await signal.putSenderKey(conversation, me, _distHex(d), n.record.bytes, isOwn: true, at: now);
          await db.settingsDao.deleteSetting(_sentKey(conversation));
          cur = await _current(conversation, me);
        }
        final key = cur!;
        await _handOver(conversation, me, key.dist);
        final out = _crypto.groupEncrypt(me, _distBytes(key.dist), SenderKeyRecord(key.record), payload);
        await db.transaction(() async {
          await signal.putSenderKey(conversation, me, key.dist, out.record.bytes, isOwn: true);
          await db.customStatement(
            'UPDATE sig_sender_keys SET msg_count = msg_count + 1 WHERE conversation = ? AND sender = ? '
            'AND distribution_id = ?',
            [conversation, me, key.dist],
          );
        });
        return base64.encode(out.ciphertext);
      });

  /// The current distribution message to each recipient that hasn't had
  /// it, over a session whose identity key matches the chain (B3).
  Future<void> _handOver(String conversation, String me, String dist) async {
    final raw = await db.settingsDao.getSetting(_sentKey(conversation));
    final parts = raw?.split('|');
    final done = parts != null && parts.first == dist ? parts.skip(1).toSet() : <String>{};
    final rec = await signal.getSenderKey(conversation, me, dist);
    if (rec == null) throw StateError('own sender key missing');
    final skdm = _crypto.senderKeyDistribution(me, _distBytes(dist), SenderKeyRecord(rec));
    final body = utf8.encode(jsonEncode({
      'v': 1,
      'chat': conversation,
      'dist': dist,
      'skdm': base64.encode(skdm),
    }));
    final missing = <String>[];
    for (final e in (await chain.recipients(conversation)).entries) {
      if (done.contains(e.key)) continue;
      final open = await signal.getSession(e.key) != null;
      final bundle = open ? null : await sessions.bundleFor(e.key);
      // After the fetch, which may have moved the pin.
      final pin = await db.contactKeys.pinnedIdentity(e.key);
      final viaPin = pin != null && pin.identityKey == e.value.ik;
      if (!viaPin || !open && bundle == null) {
        missing.add(e.key);
        continue;
      }
      try {
        final sealed = await sessions.seal(e.key, body, bundle: bundle);
        await sessions.server.create(
          recipient: e.key,
          conversation: conversation,
          kind: 'sender_key',
          body: sealed,
        );
        done.add(e.key);
        await db.settingsDao.setSetting(_sentKey(conversation), [dist, ...done].join('|'));
      } catch (err) {
        debugPrint('[SenderKey] hand-over to a member failed: $err');
        missing.add(e.key);
      }
    }
    if (missing.isNotEmpty) {
      throw StateError('sender key not yet with ${missing.length} member(s)');
    }
  }

  // ── Receiving ──

  /// A `sender_key` envelope: taken only from a current member, over a
  /// session whose identity key is the one the chain holds for them.
  Future<bool> take(EnvelopeRow env) async {
    final v = await chain.sync(env.conversation).catchError((_) => chain.view(env.conversation));
    final m = v.state.members[env.sender];
    if (m == null || v.state.fork) return false;
    final r = await sessions.openRaw<Map<String, dynamic>>(env.sender, env.body,
        decode: (bytes) {
          final j = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
          if (j['v'] != 1 || j['chat'] != env.conversation || j['dist'] is! String || j['skdm'] is! String) {
            throw const FormatException('bad sender_key');
          }
          return j;
        },
        commit: (j, peerIk) async {
          if (base64.encode(peerIk) != m.ik) return false;
          final dist = j['dist'] as String;
          final rec = _crypto.senderKeyTake(env.sender, _distBytes(dist), base64.decode(j['skdm'] as String));
          await db.customStatement(
            'UPDATE sig_sender_keys SET is_current = 0 WHERE conversation = ? AND sender = ?',
            [env.conversation, env.sender],
          );
          await signal.putSenderKey(env.conversation, env.sender, dist, rec.bytes);
          return true;
        });
    if (r.state == 'ready') {
      onKeyArrived?.call();
    } else {
      debugPrint("[SenderKey] a member's new key did not open: ${r.reason}");
    }
    return r.state == 'ready';
  }

  /// Opens one scheme-3 row on a copy of the sender's key, saves nothing.
  Future<({GroupOpen open, String? dist, SenderKeyRecord? record})> _decrypt(
      MessagesTableData row) async {
    ({GroupOpen open, String? dist, SenderKeyRecord? record}) not(String st, String r) =>
        (open: GroupOpen.not(st, r), dist: null, record: null);
    final conversation = row.conversationId;
    final sender = row.senderId;
    final List<int> ct;
    try {
      ct = base64.decode(row.envelope!);
    } catch (_) {
      return not('failed', DecryptReason.badEnvelope);
    }
    final rows = await db.customSelect(
      'SELECT distribution_id FROM sig_sender_keys WHERE conversation = ? AND sender = ? '
      'ORDER BY is_current DESC, created_at DESC',
      variables: [Variable.withString(conversation), Variable.withString(sender)],
    ).get();
    for (final r in rows) {
      final d = r.read<String>('distribution_id');
      final rec = await signal.getSenderKey(conversation, sender, d);
      if (rec == null) continue;
      final ({Uint8List payload, SenderKeyRecord record}) out;
      try {
        out = _crypto.groupDecrypt(sender, SenderKeyRecord(rec), Uint8List.fromList(ct));
      } on KbCryptoException catch (e) {
        if (e.code == KbCode.duplicate) {
          return not('key_missing', DecryptReason.contentKeyLost);
        }
        continue;
      }
      try {
        final p = InnerPayload.decode(out.payload,
            expectId: row.serverId!, expectChat: conversation);
        if (p.head == null) return not('failed', DecryptReason.badPayload);
        return (open: GroupOpen.ok(p), dist: d, record: out.record);
      } catch (_) {
        return not('failed', DecryptReason.badPayload);
      }
    }
    return not('pending', DecryptReason.noSenderKey);
  }

  /// The sender must be a member at the head the message carries.
  static GroupOpen _atHead(ChainView v, String sender, InnerPayload p) {
    final members = v.membersAt[p.head!.hash];
    if (members == null) {
      return const GroupOpen.not('pending', DecryptReason.chainBehind);
    }
    return members.contains(sender)
        ? GroupOpen.ok(p)
        : const GroupOpen.not('failed', DecryptReason.badPayload);
  }

  /// [open] for a notification's text: the same checks on a copy. It saves
  /// nothing, asks nobody, fetches nothing and starts no timer.
  Future<GroupOpen> openCopy(MessagesTableData row) async {
    final r = (await _decrypt(row)).open;
    final p = r.payload;
    return p == null
        ? r
        : _atHead(await chain.view(row.conversationId), row.senderId, p);
  }

  /// Opens one scheme-3 row: the sender must be a member at the head the
  /// message carries; an unknown head fetches the chain and holds the row
  /// as `chain_behind` (never a fork, R2-M11). [commit] saves the message's
  /// own key in the transaction that moves the sender key on: with only one
  /// of the two saved, the message can never be opened again.
  Future<GroupOpen> open(
    MessagesTableData row, {
    required Future<void> Function(InnerPayload payload) commit,
  }) async {
    final conversation = row.conversationId;
    final sender = row.senderId;
    final out = await _decrypt(row);
    final p = out.open.payload;
    if (p == null) {
      if (out.open.reason == DecryptReason.noSenderKey) {
        final waited = _nowMs() - row.createdAt.millisecondsSinceEpoch;
        if (waited > noSenderKeyWait.inMilliseconds) {
          unawaited(sessions.requestResend(sender, row.serverId!, conversation, sent: row.createdAt));
        } else {
          Timer(noSenderKeyWait - Duration(milliseconds: max(0, waited)), () => onKeyArrived?.call());
        }
      }
      return out.open;
    }
    var v = await chain.view(conversation);
    if (!v.knows(p.head!.hash)) {
      if (p.head!.seq > v.state.seq) _behind.add(conversation);
      try {
        v = await chain.sync(conversation);
      } catch (_) {}
    }
    final r = _atHead(v, sender, p);
    if (r.payload != null) {
      await db.transaction(() async {
        await signal.putSenderKey(conversation, sender, out.dist!, out.record!.bytes);
        await commit(p);
      });
    }
    return r;
  }

  /// The head this phone's next group message carries.
  Future<PayloadHead?> head(String conversation) async {
    final s = (await chain.view(conversation)).state;
    return s.hasChain ? PayloadHead(s.seq, s.head) : null;
  }

  // ── Resend (§8, §9) ──

  /// Whether [requester] may get group message [row] again: a current
  /// member whose membership covered the message (R2-B4).
  Future<bool> resendAllowed(String chat, String requester, MessagesTableData row) async {
    var s = (await chain.view(chat)).state;
    if (!s.isMember(requester)) {
      // Perhaps an accept this phone hasn't fetched yet.
      try {
        s = (await chain.sync(chat)).state;
      } catch (_) {}
    }
    if (!s.isMember(requester)) return false;
    final at = row.createdAt.millisecondsSinceEpoch;
    return (await chain.periods(chat, requester)).any((p) => p.covers(at));
  }

  /// A `resend_request` with an empty `msg`: the requester signed in again
  /// and lost every sender key and 1:1 session (D5). A current member gets a
  /// new key, over a new session.
  Future<void> onKeyRequest(EnvelopeRow env) async {
    final s = (await chain.view(env.conversation)).state;
    if (!s.isMember(env.sender)) return;
    try {
      await sessions.restartSession(env.sender);
    } catch (e) {
      debugPrint('[SenderKey] new session failed: $e');
    }
    await newSenderKey(env.conversation);
  }

  /// After a sign-in (D5): one empty request per group, to each member.
  /// Only after a real sign-out and sign-in ([kP5AskAfterSignIn], set by
  /// the sign-out wipe), never on a phone's first build-6 start, and spaced
  /// out so the server's rate limit isn't hit (device check, 2026-12-18).
  /// The marker stays until every request went out.
  Future<void> askAfterSignIn({Duration gap = const Duration(milliseconds: 400)}) async {
    if (await db.settingsDao.getSetting(kP5AskAfterSignIn) == null) return;
    final me = await _myId();
    final convs = await db.customSelect(
      "SELECT DISTINCT conversation FROM chain_steps WHERE status = 'accepted'",
    ).get();
    var failed = false;
    for (final c in convs) {
      final conversation = c.read<String>('conversation');
      for (final u in (await chain.recipients(conversation)).keys) {
        if (u == me) continue;
        try {
          await sessions.server.create(
            recipient: u,
            conversation: conversation,
            kind: 'resend_request',
            body: base64.encode(utf8.encode(jsonEncode({'v': 1, 'msg': '', 'chat': conversation}))),
          );
        } catch (e) {
          failed = true;
          debugPrint('[SenderKey] sign-in request failed: $e');
        }
        if (gap > Duration.zero) await Future<void>.delayed(gap);
      }
    }
    if (!failed) await db.settingsDao.deleteSetting(kP5AskAfterSignIn);
  }
}
