import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/crypto/inner_payload.dart';
import '../core/crypto/kb_crypto.dart';
import '../core/network/pocketbase_client.dart';
import '../core/utils/serial_per_key.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/contact_key_store.dart';
import '../data/local/database/content_key_store.dart';
import '../data/local/database/signal_store.dart';
import 'envelope_queue.dart' show DecryptReason;
import 'identity_service.dart';

/// Direct envelopes on the server (§4 `envelopes`), so tests use a fake.
abstract interface class EnvelopeServer {
  Future<List<EnvelopeRow>> list();
  Future<void> create({
    required String recipient,
    required String conversation,
    required String kind,
    required String body,
  });
  Future<void> delete(String id);
  Future<void Function()> watchCreates(void Function() onCreate);
}

class EnvelopeRow {
  const EnvelopeRow({
    required this.id,
    required this.sender,
    required this.conversation,
    required this.kind,
    required this.body,
  });
  final String id;
  final String sender;
  final String conversation;
  final String kind;
  final String body;
}

class PbEnvelopeServer implements EnvelopeServer {
  PbEnvelopeServer(this._client, this._me);
  final PocketBaseClient Function() _client;
  final Future<String?> Function() _me;
  RecordService get _col => _client().pb.collection('envelopes');

  @override
  Future<List<EnvelopeRow>> list() async => [
    for (final r in await _col.getFullList(sort: 'created'))
      EnvelopeRow(
        id: r.id,
        sender: r.getStringValue('sender'),
        conversation: r.getStringValue('conversation'),
        kind: r.getStringValue('kind'),
        body: r.getStringValue('body'),
      ),
  ];

  @override
  Future<void> create({
    required String recipient,
    required String conversation,
    required String kind,
    required String body,
  }) async => _col.create(body: {
    'recipient': recipient,
    'sender': await _me(),
    'conversation': conversation,
    'kind': kind,
    'body': body,
  });

  @override
  Future<void> delete(String id) => _col.delete(id);

  @override
  Future<void Function()> watchCreates(void Function() onCreate) async {
    final cancel = await _col.subscribe('*', (e) {
      if (e.action == 'create') onCreate();
    });
    return () => unawaited(cancel());
  }
}

/// What opening one scheme-2 envelope gave.
class SessionOpen {
  const SessionOpen.ok(this.payload) : state = 'ready', reason = null;
  const SessionOpen.not(this.state, this.reason) : payload = null;
  final InnerPayload? payload;
  final String state;
  final String? reason;
}

/// Signal P4 (§3, §8): 1:1 sessions. One [SerialPerKey] slot per peer
/// covers the FFI call and the Drift commit (the drain and the envelope
/// queue share it), so two writers never touch one session at once.
/// Network calls happen outside the slot.
class SessionService {
  SessionService({
    required this.db,
    required this.signal,
    required this.identity,
    required this.keys,
    required this.server,
    required Future<String?> Function() myId,
    Future<Map<String, dynamic>?> Function(String userId)? fetchBundle,
  }) : _myId = myId,
       _fetchBundle = fetchBundle;

  final AppDatabase db;
  final SignalStore signal;
  final IdentityService identity;
  final ContentKeyStore keys;
  final EnvelopeServer server;
  final Future<String?> Function() _myId;
  final Future<Map<String, dynamic>?> Function(String userId)? _fetchBundle;

  final slots = SerialPerKey();
  KbCrypto get _crypto => identity.crypto;

  /// Resend requests already sent this run, by record id.
  final _asked = <String>{};

  // ── Sending ──

  /// The bundle a session to [peer] starts from, or null when this chat
  /// can't use scheme 2: no identity pinned, a pin not `pinned` (forced and
  /// unverified, or a quiet line), or no bundle, or a bundle whose identity
  /// key isn't the pin (§8 "Starting a session").
  Future<PeerBundle?> bundleFor(String peer) async {
    final pin = await db.contactKeys.pinnedIdentity(peer);
    if (pin == null || pin.idState != IdState.pinned) return null;
    var row = identity.bundleOf(peer);
    if (row == null || row['identity_key'] != pin.identityKey) {
      try {
        row = await _fetchBundle?.call(peer) ?? row;
      } catch (_) {}
    }
    if (row == null || row['identity_key'] != pin.identityKey) return null;
    try {
      return (
        identityKey: base64.decode(row['identity_key'] as String),
        registrationId: (row['registration_id'] as num).toInt(),
        signedId: (row['spk_id'] as num).toInt(),
        signedPublic: base64.decode(row['spk_pub'] as String),
        signedSignature: base64.decode(row['spk_sig'] as String),
        kyberId: (row['kpk_id'] as num).toInt(),
        kyberPublic: base64.decode(row['kpk_pub'] as String),
        kyberSignature: base64.decode(row['kpk_sig'] as String),
      );
    } catch (_) {
      return null;
    }
  }

  /// True when [peer] can get scheme 2 now (a session, or a usable bundle).
  Future<bool> canSeal(String peer) async =>
      await db.contactKeys.isSendBlocked(peer) == false &&
      (await signal.getSession(peer) != null || await bundleFor(peer) != null);

  /// Seals [payload] for [peer] and saves the session. Runs inside the
  /// caller's transaction when there is one, so the drain stores the
  /// envelope and the session together. Throws when no session can start.
  Future<String> seal(String peer, List<int> payload, {PeerBundle? bundle}) async {
    final me = await identity.own();
    if (me == null) throw StateError('no identity on this phone');
    final pin = await db.contactKeys.pinnedIdentity(peer);
    if (pin == null) throw StateError('no identity pinned for the peer');
    return slots.run(peer, () async {
      final existing = await signal.getSession(peer);
      SessionRecord session;
      if (existing != null) {
        session = SessionRecord(existing);
      } else {
        final b = bundle ?? await bundleFor(peer);
        if (b == null) throw StateError('no bundle for the peer');
        session = _crypto.sessionStart(me.pair, me.registrationId, peer, b);
      }
      final out = _crypto.sessionEncrypt(
        me.pair,
        me.registrationId,
        peer,
        base64.decode(pin.identityKey!),
        session,
        payload,
      );
      await db.transaction(() => signal.putSession(peer, out.session.bytes));
      return base64.encode([out.type, ...out.ciphertext]);
    });
  }

  // ── Receiving ──

  /// Opens one scheme-2 envelope from [peer] for row [recordId] in
  /// [conversationId]. On success [commit] runs in the same transaction
  /// that saves the session and the seen base key (§3 step 2).
  ///
  /// [recordId] null (a `resend`): the payload names the row, and [commit]
  /// decides whether it is accepted (false keeps the session, stores nothing).
  Future<SessionOpen> open(
    String peer,
    String envelope,
    String? recordId,
    String conversationId, {
    required Future<bool> Function(InnerPayload p) commit,
  }) async {
    final r = await openRaw<InnerPayload>(peer, envelope,
        decode: (bytes) {
          var expectId = recordId;
          if (expectId == null) {
            final m = jsonDecode(utf8.decode(bytes));
            expectId = m is Map && m['id'] is String ? m['id'] as String : '';
          }
          return InnerPayload.decode(bytes,
              expectId: expectId, expectChat: conversationId);
        },
        commit: (p, _) => commit(p));
    return r.state == 'ready' ? SessionOpen.ok(r.value) : SessionOpen.not(r.state, r.reason);
  }

  /// Opens one scheme-2 envelope from [peer] and hands its payload, decoded
  /// by [decode], to [commit] with the peer's identity key, in the same
  /// transaction that saves the session (P5: `sender_key` envelopes use it).
  /// [decode] throwing is `bad_payload`; [commit] returning false too.
  Future<({String state, String? reason, T? value})> openRaw<T>(
    String peer,
    String envelope, {
    required T Function(Uint8List payload) decode,
    required Future<bool> Function(T value, Uint8List peerIdentity) commit,
  }) async {
    ({String state, String? reason, T? value}) not(String st, String r) =>
        (state: st, reason: r, value: null);
    final pin = await db.contactKeys.get(peer);
    if (pin == null || !pin.hasIdentity) {
      return not('pending', DecryptReason.untrustedIdentity);
    }
    if (pin.idState == IdState.unconfirmed) {
      return not('pending', DecryptReason.heldUnverified);
    }
    final me = await identity.own();
    if (me == null) {
      return not('pending', DecryptReason.noSession);
    }
    final List<int> bytes;
    try {
      bytes = base64.decode(envelope);
      if (bytes.length < 2 || (bytes[0] != 2 && bytes[0] != 3)) {
        return not('failed', DecryptReason.badEnvelope);
      }
    } catch (_) {
      return not('failed', DecryptReason.badEnvelope);
    }
    return slots.run(peer, () async {
      final session = await signal.getSession(peer);
      final prekeys = [
        for (final p in await signal.allPrekeys())
          (PrekeyRecord(p.signed), PrekeyRecord(p.kyber)),
      ];
      final seen = [
        for (final (k, s, b) in await signal.seenBaseKeys())
          (kyberId: k, signedId: s, baseKey: b),
      ];
      final ({
        Uint8List payload,
        SessionRecord session,
        SeenBaseKey? seen,
        Uint8List peerIdentity,
      }) r;
      try {
        r = _crypto.sessionDecrypt(
          me.pair,
          me.registrationId,
          peer,
          pinnedIdentity: base64.decode(pin.identityKey!),
          session: session == null ? null : SessionRecord(session),
          prekeys: prekeys,
          seen: seen,
          type: bytes[0],
          ciphertext: Uint8List.fromList(bytes.sublist(1)),
        );
      } on KbCryptoException catch (e) {
        return switch (e.code) {
          KbCode.noSession => not('pending', DecryptReason.noSession),
          KbCode.invalidPrekey => not('pending', DecryptReason.invalidPrekey),
          KbCode.untrustedIdentity =>
            not('pending', DecryptReason.untrustedIdentity),
          KbCode.duplicate => not('key_missing', DecryptReason.contentKeyLost),
          _ => not('failed', DecryptReason.badEnvelope),
        };
      }
      final T p;
      try {
        p = decode(r.payload);
      } catch (_) {
        // The session still moved on: keep it, so the next message opens.
        await db.transaction(() => signal.putSession(peer, r.session.bytes));
        return not('failed', DecryptReason.badPayload);
      }
      var taken = false;
      await db.transaction(() async {
        await signal.putSession(peer, r.session.bytes);
        final s = r.seen;
        if (s != null) await signal.addSeenBaseKey(s.kyberId, s.signedId, s.baseKey);
        taken = await commit(p, r.peerIdentity);
      });
      return taken
          ? (state: 'ready', reason: null, value: p)
          : not('failed', DecryptReason.badPayload);
    });
  }

  // ── Resend (§8 "Messages that can't be opened", D-21) ──

  /// Asks [sender] to send [recordId] again. Once per row per run.
  Future<void> requestResend(String sender, String recordId, String chat) async {
    if (!_asked.add(recordId)) return;
    try {
      await server.create(
        recipient: sender,
        conversation: chat,
        kind: 'resend_request',
        body: base64.encode(
          utf8.encode(jsonEncode({'v': 1, 'msg': recordId, 'chat': chat})),
        ),
      );
    } catch (e) {
      _asked.remove(recordId);
      debugPrint('[Session] resend request failed: $e');
    }
  }

  /// A peer asked for one of my messages. Answered only if I still have it
  /// and [requester] was its recipient (the 1:1 peer of that chat). The
  /// answer always goes over a NEW session (P4 open items, 2026-12-16), so a
  /// request after "Reset secure session" can't loop.
  Future<void> answerResend(EnvelopeRow env) async {
    final Map<String, dynamic> j;
    try {
      j = jsonDecode(utf8.decode(base64.decode(env.body))) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final id = j['msg'], chat = j['chat'];
    if (j['v'] != 1 || id is! String || chat is! String || chat != env.conversation) {
      return;
    }
    final me = await _myId();
    final row = await db.messagesDao.getMessageByServerId(id);
    if (row == null || row.senderId != me || row.conversationId != chat) return;
    final conv = await db.conversationsDao.getConversationById(chat);
    if (conv?.type == 'group') {
      // P5: a current member who was a member at that message's head.
      final ok = groupResendAllowed;
      if (ok == null || !await ok(chat, env.sender, row)) return;
    } else {
      final members = await db.conversationsDao.getMembersForConversation(chat);
      if (!members.any((m) => m.userId == env.sender)) return;
    }
    final ck = await keys.get(id);
    if (ck == null) return;
    final media = await keys.mediaForMessage(id);
    final payload = InnerPayload(
      id: id,
      chat: chat,
      contentKey: ck,
      media: [
        for (final m in media)
          PayloadMedia(
            id: m.mediaId,
            key: m.key,
            fileSha256: m.fileSha256,
            thumbSha256: m.thumbSha256,
          ),
      ],
    ).encode();
    final bundle = await bundleFor(env.sender);
    if (bundle == null) return; // no usable pin: the bubble gives up after 7 days
    await slots.run(env.sender, () => db.transaction(() => signal.deleteSession(env.sender)));
    final sealed = await seal(env.sender, payload, bundle: bundle);
    await server.create(
      recipient: env.sender,
      conversation: chat,
      kind: 'resend',
      body: sealed,
    );
  }

  /// A `resend` from [env.sender]: accepted only for a row that sender sent.
  /// Its content key is stored like any other (the envelope queue then sees
  /// "already have it"). If the body still fails, the row stays pending.
  Future<bool> takeResend(EnvelopeRow env) async {
    final List<int> bytes;
    try {
      bytes = base64.decode(env.body);
    } catch (_) {
      return false;
    }
    if (bytes.isEmpty) return false;
    final r = await open(env.sender, env.body, null, env.conversation,
        commit: (p) async {
      final row = await db.messagesDao.getMessageByServerId(p.id);
      if (row == null ||
          row.senderId != env.sender ||
          row.conversationId != p.chat ||
          (row.scheme != 2 && row.scheme != 3) ||
          row.decryptState == 'ready') {
        return false;
      }
      await _storeKeys(p.id, p);
      await db.messagesDao.setDecryptVerdict(row.localId, 'ready', null);
      readyAfterResend?.call(row.localId);
      return true;
    });
    return r.state == 'ready';
  }

  /// Signal P5: whether [requester] may get group message [row] again.
  Future<bool> Function(String chat, String requester, MessagesTableData row)?
      groupResendAllowed;

  /// A row a resend just made ready: the decrypt pass reads its body.
  void Function(String localId)? readyAfterResend;

  Future<void> _storeKeys(String id, InnerPayload p) async {
    await keys.put(id, p.contentKey);
    for (final m in p.media) {
      await keys.putMedia(MediaKey(
        mediaId: m.id,
        messageId: id,
        key: m.key,
        fileNonce: const [],
        fileSha256: m.fileSha256,
        thumbSha256: m.thumbSha256,
      ));
    }
  }

  /// "Reset secure session" (P4 open items, 2026-12-16): only this phone's
  /// session with [peer] goes; the next send starts a new one.
  Future<void> resetSession(String peer) =>
      slots.run(peer, () => db.transaction(() => signal.deleteSession(peer)));
}
