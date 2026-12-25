import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'kb_signal_bindings.dart';

export 'kb_signal_bindings.dart' show KbCode, KbCryptoException;

// Each record kind is its own type, so one can't be passed for another.
// The bytes are libsignal's own serialization: Dart never parses them.
extension type const IdentityKeyPair(Uint8List bytes) {}
extension type const SessionRecord(Uint8List bytes) {}
extension type const PrekeyRecord(Uint8List bytes) {}
extension type const SenderKeyRecord(Uint8List bytes) {}

/// A first message accepted under (Kyber id, signed id): kept in
/// `sig_seen_base_keys` so a replay is refused (spike S6).
typedef SeenBaseKey = ({int kyberId, int signedId, Uint8List baseKey});

/// What `prekeys_new` returns: the two records to keep, and the public halves
/// to publish.
typedef NewPrekeys = ({
  PrekeyRecord signed,
  PrekeyRecord kyber,
  Uint8List signedPublic,
  Uint8List signedSignature,
  Uint8List kyberPublic,
  Uint8List kyberSignature,
});

/// A peer's published bundle, pinned identity key included.
typedef PeerBundle = ({
  Uint8List identityKey,
  int registrationId,
  int signedId,
  Uint8List signedPublic,
  Uint8List signedSignature,
  int kyberId,
  Uint8List kyberPublic,
  Uint8List kyberSignature,
});

/// The Dart API over libkb_signal (signal-protocol.md §1). Stateless: every
/// call takes records and returns the changed ones; the caller saves them
/// ([SignalStore]). Calls are synchronous, about 1 ms on the Redmi S2.
/// Failures throw [KbCryptoException] with the code. Callers take it as a
/// constructor argument, so widget tests pass a fake.
class KbCrypto {
  KbCrypto([KbSignalBindings? bindings])
    : _b = bindings ?? KbSignalBindings.open();

  final KbSignalBindings _b;

  static Uint8List? _absent(Uint8List f) => f.isEmpty ? null : f;

  ({IdentityKeyPair pair, int registrationId, Uint8List publicKey})
  identityNew() {
    final o = _b.call('identity_new', KbFields());
    return (
      pair: IdentityKeyPair(o[0]),
      registrationId: KbFields.readU32(o[1]),
      publicKey: o[2],
    );
  }

  NewPrekeys prekeysNew(
    IdentityKeyPair pair,
    int signedId,
    int kyberId,
    int nowMs,
  ) {
    final o = _b.call(
      'prekeys_new',
      KbFields().bytes(pair.bytes).u32(signedId).u32(kyberId).u64(nowMs),
    );
    return (
      signed: PrekeyRecord(o[0]),
      kyber: PrekeyRecord(o[1]),
      signedPublic: o[2],
      signedSignature: o[3],
      kyberPublic: o[4],
      kyberSignature: o[5],
    );
  }

  /// PQXDH from the peer's bundle. Throws -7 when a bundle signature is bad.
  /// On top of [current], the peer's messages on the old session still open.
  SessionRecord sessionStart(
    IdentityKeyPair pair,
    int registrationId,
    String peer,
    PeerBundle b, {
    SessionRecord? current,
  }) {
    final o = _b.call(
      'session_start',
      KbFields()
          .bytes(pair.bytes)
          .u32(registrationId)
          .str(peer)
          .bytes(b.identityKey)
          .u32(b.registrationId)
          .u32(b.signedId)
          .bytes(b.signedPublic)
          .bytes(b.signedSignature)
          .u32(b.kyberId)
          .bytes(b.kyberPublic)
          .bytes(b.kyberSignature)
          .bytes(current?.bytes ?? const []),
    );
    return SessionRecord(o[0]);
  }

  /// [type] is 3 for a first message, 2 after.
  ({int type, Uint8List ciphertext, SessionRecord session}) sessionEncrypt(
    IdentityKeyPair pair,
    int registrationId,
    String peer,
    Uint8List peerIdentity,
    SessionRecord session,
    List<int> payload,
  ) {
    final o = _b.call(
      'session_encrypt',
      KbFields()
          .bytes(pair.bytes)
          .u32(registrationId)
          .str(peer)
          .bytes(peerIdentity)
          .bytes(session.bytes)
          .bytes(payload),
    );
    return (type: o[0][0], ciphertext: o[1], session: SessionRecord(o[2]));
  }

  /// Opens one 1:1 message. [seen] goes back as `seen` when this was a first
  /// message, to store in the same transaction as the session.
  ({
    Uint8List payload,
    SessionRecord session,
    SeenBaseKey? seen,
    Uint8List peerIdentity,
  })
  sessionDecrypt(
    IdentityKeyPair pair,
    int registrationId,
    String peer, {
    Uint8List? pinnedIdentity,
    SessionRecord? session,
    List<(PrekeyRecord signed, PrekeyRecord kyber)> prekeys = const [],
    List<SeenBaseKey> seen = const [],
    required int type,
    required Uint8List ciphertext,
  }) {
    final o = _b.call(
      'session_decrypt',
      KbFields()
          .bytes(pair.bytes)
          .u32(registrationId)
          .str(peer)
          .opt(pinnedIdentity)
          .opt(session?.bytes)
          .list([
            for (final (s, k) in prekeys)
              KbFields().bytes(s.bytes).bytes(k.bytes).take(),
          ])
          .list([
            for (final s in seen)
              KbFields().u32(s.kyberId).u32(s.signedId).bytes(s.baseKey).take(),
          ])
          .byte(type)
          .bytes(ciphertext),
    );
    final t = _absent(o[2]);
    final triple = t == null ? null : KbFields.split(t);
    return (
      payload: o[0],
      session: SessionRecord(o[1]),
      seen: triple == null
          ? null
          : (
              kyberId: KbFields.readU32(triple[0]),
              signedId: KbFields.readU32(triple[1]),
              baseKey: triple[2],
            ),
      peerIdentity: o[3],
    );
  }

  /// A resend request for a message that didn't open.
  Uint8List decryptionError(Uint8List ciphertext, int type, int originalMs) =>
      _b.call(
        'decryption_error',
        KbFields().bytes(ciphertext).byte(type).u64(originalMs),
      )[0];

  ({SenderKeyRecord record, Uint8List distribution}) senderKeyNew(
    String ownId,
    Uint8List distributionId,
  ) {
    final o = _b.call(
      'sender_key_new',
      KbFields().str(ownId).bytes(distributionId),
    );
    return (record: SenderKeyRecord(o[0]), distribution: o[1]);
  }

  /// The distribution message of an own record that already exists (P5).
  Uint8List senderKeyDistribution(
    String ownId,
    Uint8List distributionId,
    SenderKeyRecord record,
  ) => _b.call(
    'sender_key_dist',
    KbFields().str(ownId).bytes(distributionId).bytes(record.bytes),
  )[0];

  SenderKeyRecord senderKeyTake(
    String sender,
    Uint8List distributionId,
    Uint8List distribution,
  ) => SenderKeyRecord(
    _b.call(
      'sender_key_take',
      KbFields().str(sender).bytes(distributionId).bytes(distribution),
    )[0],
  );

  ({Uint8List ciphertext, SenderKeyRecord record}) groupEncrypt(
    String ownId,
    Uint8List distributionId,
    SenderKeyRecord record,
    List<int> payload,
  ) {
    final o = _b.call(
      'group_encrypt',
      KbFields()
          .str(ownId)
          .bytes(distributionId)
          .bytes(record.bytes)
          .bytes(payload),
    );
    return (ciphertext: o[0], record: SenderKeyRecord(o[1]));
  }

  ({Uint8List payload, SenderKeyRecord record}) groupDecrypt(
    String sender,
    SenderKeyRecord? record,
    Uint8List ciphertext,
  ) {
    final o = _b.call(
      'group_decrypt',
      KbFields().str(sender).opt(record?.bytes).bytes(ciphertext),
    );
    return (payload: o[0], record: SenderKeyRecord(o[1]));
  }

  /// [privateKey] is an identity key pair, or the old raw 32-byte X25519 key.
  Uint8List xeddsaSign(Uint8List privateKey, List<int> message) =>
      _b.call('xeddsa_sign', KbFields().bytes(privateKey).bytes(message))[0];

  /// [publicKey]: libsignal's 33 bytes, or a raw 32-byte X25519 key.
  bool xeddsaVerify(Uint8List publicKey, List<int> message, List<int> sig) =>
      _b.call(
        'xeddsa_verify',
        KbFields().bytes(publicKey).bytes(message).bytes(sig),
      )[0][0] ==
      1;

  /// The canonical recovery key gives the X-Wing backup public key (1,216
  /// bytes) and the reset public key (32). The seeds never leave Rust.
  ({Uint8List xwingPublic, Uint8List resetPublic}) recoveryDerive(
    String recoveryKey,
    String userId,
  ) {
    final o = _b.call(
      'recovery_derive',
      KbFields().str(recoveryKey).str(userId),
    );
    return (xwingPublic: o[0], resetPublic: o[1]);
  }

  Uint8List resetSign(String recoveryKey, String userId, List<int> message) =>
      _b.call(
        'reset_sign',
        KbFields().str(recoveryKey).str(userId).bytes(message),
      )[0];

  bool resetVerify(Uint8List publicKey, List<int> message, List<int> sig) =>
      _b.call(
        'reset_verify',
        KbFields().bytes(publicKey).bytes(message).bytes(sig),
      )[0][0] ==
      1;

  Uint8List xwingSeal(
    Uint8List publicKey,
    List<int> plaintext,
    List<int> associatedData,
  ) => _b.call(
    'xwing_seal',
    KbFields().bytes(publicKey).bytes(plaintext).bytes(associatedData),
  )[0];

  /// One plaintext per chunk, null for a chunk this key doesn't open.
  List<Uint8List?> xwingOpen(
    String recoveryKey,
    String userId,
    List<(Uint8List sealed, List<int> associatedData)> chunks,
  ) {
    final o = _b.call(
      'xwing_open',
      KbFields().str(recoveryKey).str(userId).list([
        for (final (s, ad) in chunks) KbFields().bytes(s).bytes(ad).take(),
      ]),
    );
    return [for (final p in KbFields.splitList(o[0])) _absent(p)];
  }

  /// The debug "Crypto self-test" (P2 exit check): a 1:1 PQXDH round trip
  /// both ways and a group round trip. Throws on any mismatch.
  Duration selfTest() {
    final sw = Stopwatch()..start();
    final a = identityNew();
    final b = identityNew();
    final pk = prekeysNew(b.pair, 1, 2, DateTime.now().millisecondsSinceEpoch);
    var aS = sessionStart(a.pair, a.registrationId, 'selftest_bob', (
      identityKey: b.publicKey,
      registrationId: b.registrationId,
      signedId: 1,
      signedPublic: pk.signedPublic,
      signedSignature: pk.signedSignature,
      kyberId: 2,
      kyberPublic: pk.kyberPublic,
      kyberSignature: pk.kyberSignature,
    ));
    final m1 = sessionEncrypt(
      a.pair,
      a.registrationId,
      'selftest_bob',
      b.publicKey,
      aS,
      utf8.encode('hello bob'),
    );
    aS = m1.session;
    final d1 = sessionDecrypt(
      b.pair,
      b.registrationId,
      'selftest_alice',
      prekeys: [(pk.signed, pk.kyber)],
      type: m1.type,
      ciphertext: m1.ciphertext,
    );
    final m2 = sessionEncrypt(
      b.pair,
      b.registrationId,
      'selftest_alice',
      a.publicKey,
      d1.session,
      utf8.encode('hi alice'),
    );
    final d2 = sessionDecrypt(
      a.pair,
      a.registrationId,
      'selftest_bob',
      pinnedIdentity: b.publicKey,
      session: aS,
      type: m2.type,
      ciphertext: m2.ciphertext,
    );
    final dist = Uint8List.fromList(
      List.generate(16, (_) => Random.secure().nextInt(256)),
    );
    final own = senderKeyNew('selftest_alice', dist);
    final theirs = senderKeyTake('selftest_alice', dist, own.distribution);
    final g = groupEncrypt(
      'selftest_alice',
      dist,
      own.record,
      utf8.encode('hi group'),
    );
    final gd = groupDecrypt('selftest_alice', theirs, g.ciphertext);
    final ok =
        m1.type == 3 &&
        m2.type == 2 &&
        utf8.decode(d1.payload) == 'hello bob' &&
        d1.seen != null &&
        _same(d1.peerIdentity, a.publicKey) &&
        utf8.decode(d2.payload) == 'hi alice' &&
        utf8.decode(gd.payload) == 'hi group';
    if (!ok) throw StateError('crypto self-test mismatch');
    return sw.elapsed;
  }

  static bool _same(List<int> x, List<int> y) =>
      x.length == y.length &&
      Iterable<int>.generate(x.length).every((i) => x[i] == y[i]);
}
