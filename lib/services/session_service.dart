import 'dart:async';
import 'dart:collection';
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

/// When this phone last signed out (ms): the history backup may bring back
/// the keys of messages from before it, never of later ones.
const kSignedOutAt = 'signed_out_at';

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

  /// The server takes 20 new envelopes in 5 seconds from one address, and two
  /// phones on one Wi-Fi share that. So 10: each one waits until the tenth
  /// before it is 5 seconds old.
  final _turns = Queue.of(List.filled(10, Future<void>.value()));

  Future<void> _turn() async {
    final before = _turns.removeFirst();
    final mine = Completer<void>();
    _turns.add(mine.future);
    await before;
    Timer(const Duration(seconds: 5), mine.complete);
  }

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
  }) async {
    await _turn();
    await _col.create(body: {
      'recipient': recipient,
      'sender': await _me(),
      'conversation': conversation,
      'kind': kind,
      'body': body,
    });
  }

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

/// One scheme-2 envelope opened on a copy: what it says, and the state the
/// chat has once this step is saved.
typedef SessionStep = ({
  Uint8List payload,
  SessionRecord session,
  SeenBaseKey? seen,
  Uint8List peerIdentity,
});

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
    DateTime? Function()? serverNow,
  }) : _myId = myId,
       _fetchBundle = fetchBundle,
       _serverNow = serverNow;

  final AppDatabase db;
  final SignalStore signal;
  final IdentityService identity;
  final ContentKeyStore keys;
  final EnvelopeServer server;
  final Future<String?> Function() _myId;
  final Future<Map<String, dynamic>?> Function(String userId)? _fetchBundle;
  final DateTime? Function()? _serverNow;

  final slots = SerialPerKey();
  KbCrypto get _crypto => identity.crypto;

  /// Resend requests already sent since the sign-in, by record id.
  final _asked = <String>{};

  /// One request after the other, so a key that comes meanwhile saves its own.
  Future<void> _asks = Future.value();
  int _signIn = 0;

  @visibleForTesting
  Future<void> get asksDone => _asks;

  /// Messages sent before this aren't asked for yet: the history backup may
  /// still bring their keys. Each pass of the envelope queue sets it.
  DateTime? holdBefore;

  /// Signed out: what still waits isn't asked for, and the next sign-in may
  /// ask for everything again.
  void stop() {
    _signIn++;
    _asked.clear();
  }

  // ── Sending ──

  /// The bundle a session to [peer] starts from, or null when this chat
  /// can't use scheme 2: no identity pinned, a pin not `pinned` (forced and
  /// unverified, or a quiet line), or no bundle, or a bundle whose identity
  /// key isn't the pin (§8 "Starting a session").
  Future<PeerBundle?> bundleFor(String peer) async {
    var pin = await db.contactKeys.pinnedIdentity(peer);
    if (pin == null || pin.idState != IdState.pinned) return null;
    // Always the server's current one: every sign-in of the friend replaces
    // their prekeys, and a phone that slept then never hears of it. The last
    // one seen is only for when the server can't be reached.
    Map<String, dynamic>? row;
    try {
      row = await _fetchBundle?.call(peer);
    } catch (_) {}
    row ??= identity.bundleOf(peer);
    pin = await db.contactKeys.pinnedIdentity(peer); // the fetch may move it
    if (pin == null ||
        pin.idState != IdState.pinned ||
        row == null ||
        row['identity_key'] != pin.identityKey) {
      return null;
    }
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
      Future<SessionRecord> start() async {
        final b = bundle ?? await bundleFor(peer);
        if (b == null) throw StateError('no bundle for the peer');
        return _start(me, peer, b, existing);
      }

      encrypt(SessionRecord session) => _crypto.sessionEncrypt(
        me.pair,
        me.registrationId,
        peer,
        base64.decode(pin.identityKey!),
        session,
        payload,
      );
      ({int type, Uint8List ciphertext, SessionRecord session}) out;
      try {
        out = encrypt(existing == null ? await start() : SessionRecord(existing));
      } on KbCryptoException catch (e) {
        if (e.code != KbCode.noSession) rethrow;
        // libsignal took it out of use: the two phones were on different
        // sessions, or the peer hasn't answered for 30 days.
        out = encrypt(await start());
      }
      await db.transaction(() => signal.putSession(peer, out.session.bytes));
      return base64.encode([out.type, ...out.ciphertext]);
    });
  }

  /// A session from [b], on top of [current]: libsignal keeps the old one for
  /// what the peer still sends on it. Deleting it made their next message wait.
  SessionRecord _start(
    OwnIdentity me,
    String peer,
    PeerBundle b,
    Uint8List? current,
  ) => _crypto.sessionStart(
    me.pair,
    me.registrationId,
    peer,
    b,
    current: current == null ? null : SessionRecord(current),
  );

  /// The last new session each peer asked for, this run: from which signed
  /// prekey, and when (server time).
  final _restarted = <String, ({String from, DateTime? at})>{};

  /// A new session with [peer], who asked because they can't open ours. One
  /// serves all they ask for in one go (a key per group, a resend per
  /// message): libsignal keeps only 3 old ones, and they may still be writing
  /// on the one from before. Another starts when they have new keys, after 10
  /// minutes, or when the message they can't open was [sent] after the last
  /// one: then they lost that one too.
  Future<void> _restart(String peer, PeerBundle b, {DateTime? sent}) async {
    final from = base64.encode(b.signedPublic);
    final now = _serverNow?.call();
    final last = _restarted[peer];
    final at = last?.at;
    if (last?.from == from &&
        now != null &&
        at != null &&
        now.difference(at) < const Duration(minutes: 10) &&
        (sent == null || sent.isBefore(at))) {
      return;
    }
    await slots.run(peer, () async {
      final me = await identity.own();
      if (me == null) throw StateError('no identity on this phone');
      final s = _start(me, peer, b, await signal.getSession(peer));
      await db.transaction(() => signal.putSession(peer, s.bytes));
    });
    _restarted[peer] = (from: from, at: now);
  }

  /// [peer] signed in again and lost our session: the next message to them
  /// goes over a new one, from their current keys.
  Future<void> restartSession(String peer) async {
    final b = await bundleFor(peer);
    if (b != null) await _restart(peer, b);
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

  /// Checks one scheme-2 envelope from [peer] and opens it on a copy of the
  /// saved session. Saves nothing: [openRaw] saves the step, a notification's
  /// text throws it away.
  Future<({String state, String? reason, SessionStep? step})> openCopy(
    String peer,
    String envelope,
  ) async {
    ({String state, String? reason, SessionStep? step}) not(String st, String r) =>
        (state: st, reason: r, step: null);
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
    final session = await signal.getSession(peer);
    final prekeys = [
      for (final p in await signal.allPrekeys())
        (PrekeyRecord(p.signed), PrekeyRecord(p.kyber)),
    ];
    final seen = [
      for (final (k, s, b) in await signal.seenBaseKeys())
        (kyberId: k, signedId: s, baseKey: b),
    ];
    try {
      final step = _crypto.sessionDecrypt(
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
      return (state: 'ready', reason: null, step: step);
    } on KbCryptoException catch (e) {
      return switch (e.code) {
        KbCode.noSession => not('pending', DecryptReason.noSession),
        KbCode.invalidPrekey => not('pending', DecryptReason.invalidPrekey),
        KbCode.untrustedIdentity =>
          not('pending', DecryptReason.untrustedIdentity),
        KbCode.duplicate => not('key_missing', DecryptReason.contentKeyLost),
        // A normal message (2) that no session here opens: mostly one sealed
        // on a session lost at a sign-out, so its sender is asked again.
        KbCode.invalidMessage when bytes[0] == 2 =>
          not('pending', DecryptReason.noSession),
        _ => not('failed', DecryptReason.badEnvelope),
      };
    }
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
  }) =>
      slots.run(peer, () async {
        final c = await openCopy(peer, envelope);
        final r = c.step;
        if (r == null) return (state: c.state, reason: c.reason, value: null);
        const bad =
            (state: 'failed', reason: DecryptReason.badPayload, value: null);
        final T p;
        try {
          p = decode(r.payload);
        } catch (_) {
          // The session still moved on: keep it, so the next message opens.
          await db.transaction(() => signal.putSession(peer, r.session.bytes));
          return bad;
        }
        var taken = false;
        await db.transaction(() async {
          await signal.putSession(peer, r.session.bytes);
          final s = r.seen;
          if (s != null) await signal.addSeenBaseKey(s.kyberId, s.signedId, s.baseKey);
          taken = await commit(p, r.peerIdentity);
        });
        return taken ? (state: 'ready', reason: null, value: p) : bad;
      });

  // ── Resend (§8 "Messages that can't be opened", D-21) ──

  /// Asks [sender] to send [recordId] again, unless [sent] is before
  /// [holdBefore]. Once per row per run.
  Future<void> requestResend(String sender, String recordId, String chat,
      {DateTime? sent}) {
    final hold = holdBefore;
    if (hold != null && sent != null && sent.isBefore(hold)) return Future.value();
    if (!_asked.add(recordId)) return Future.value();
    final signIn = _signIn;
    return _asks = _asks.then((_) async {
      if (signIn == _signIn) await _ask(sender, recordId, chat);
    });
  }

  Future<void> _ask(String sender, String recordId, String chat) async {
    try {
      if (await keys.has(recordId)) return;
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
    await _restart(env.sender, bundle, sent: row.createdAt);
    final sealed = await seal(env.sender, payload);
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
    late String opened;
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
      opened = row.localId;
      return true;
    });
    if (r.state != 'ready') return false;
    // Not inside the transaction: whoever reads the body would still be
    // reading when it closes, and fail.
    readyAfterResend?.call(opened);
    return true;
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
