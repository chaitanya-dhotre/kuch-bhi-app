import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/dart.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/crypto/kb_crypto.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/contact_key_store.dart';
import '../data/local/database/signal_store.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import '../core/network/pocketbase_client.dart';
import 'security_code.dart' show forcedKeyDigits;

/// This phone's libsignal identity (slot `id3_identity_<uid>`, §3).
class OwnIdentity {
  const OwnIdentity(this.pair, this.registrationId, this.publicKey);
  final IdentityKeyPair pair;
  final int registrationId;
  final String publicKey; // base64, 33 bytes

  String encode() => jsonEncode({
    'v': 1,
    'pair': base64.encode(pair.bytes),
    'reg': registrationId,
    'pub': publicKey,
  });

  static OwnIdentity? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['v'] != 1) return null;
      return OwnIdentity(
        IdentityKeyPair(base64.decode(j['pair'] as String)),
        j['reg'] as int,
        j['pub'] as String,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Where this phone stands with its own key (the owner's side of §8, §10).
enum OwnIdentityStatus {
  /// Nothing checked yet this start, or the route isn't live yet (build 5
  /// ships before the P4 migration): nothing to do.
  unknown,

  /// Published and matching the server.
  ok,

  /// Switch day or sign-up waits for the recovery key (§10, no "Later").
  needsRecoveryKey,

  /// The server has an identity this phone doesn't (a new phone, or an
  /// out-of-date one, §3): restore with the recovery key (a `reset`), or
  /// Start fresh.
  needsRestore,

  /// Start fresh made a new identity; it waits for the operator's unlock
  /// (Home shows the 12 digits to read out, §4 `forced_key`).
  waitingForUnlock,

  /// The server's identity or reset key doesn't match this phone: "Ask
  /// Chaitanya to unlock it". Republishes once `forced_unlock` is set.
  needsOperator,
}

/// A refusal from `/api/kb/identity` (`bad_input`, `bad_time`,
/// `bad_signature`, `not_allowed`).
class IdentityRouteException implements Exception {
  const IdentityRouteException(this.status, this.code);
  final int status;
  final String code;
  @override
  String toString() => 'IdentityRouteException($status, $code)';
}

/// The server side of [IdentityService], so tests use a fake.
abstract interface class IdentityServer {
  /// POST /api/kb/identity. Returns the stored row (plus `token` after a
  /// reset or an identity-changing forced). Throws [IdentityRouteException].
  Future<Map<String, dynamic>> publish(Map<String, dynamic> body);

  /// This user's row, or null. Throws when the collection isn't there yet.
  Future<Map<String, dynamic>?> own(String uid);

  /// Every row this user may read (owner, friends, chat-mates).
  Future<List<Map<String, dynamic>>> visible();

  /// The owner's prekey fields.
  Future<void> updatePrekeys(String rowId, Map<String, dynamic> fields);

  /// Realtime: [onRow] for every created or updated row. Returns a cancel.
  Future<void Function()> subscribe(void Function(Map<String, dynamic>) onRow);

  /// Signal P6: blanks the owner's old-key backup on `users`.
  Future<void> blankKeyBackup(String uid);
}

class PbIdentityServer implements IdentityServer {
  /// [_client] is read at each call, so building the service needs no
  /// server (widget tests that never publish).
  PbIdentityServer(this._client);
  final PocketBaseClient Function() _client;
  PocketBase get _pb => _client().pb;

  @override
  Future<Map<String, dynamic>> publish(Map<String, dynamic> body) async {
    try {
      return Map<String, dynamic>.from(
        await _pb.send('/api/kb/identity', method: 'POST', body: body) as Map,
      );
    } on ClientException catch (e) {
      throw IdentityRouteException(
        e.statusCode,
        (e.response['code'] ?? e.response['data']?['code'] ?? '').toString(),
      );
    }
  }

  @override
  Future<Map<String, dynamic>?> own(String uid) async {
    final r = await _pb.collection('key_bundles').getList(
      perPage: 1,
      filter: _pb.filter('user = {:u}', {'u': uid}),
    );
    return r.items.isEmpty ? null : r.items.first.toJson();
  }

  @override
  Future<List<Map<String, dynamic>>> visible() async => [
    for (final r in await _pb.collection('key_bundles').getFullList())
      r.toJson(),
  ];

  @override
  Future<void> updatePrekeys(String rowId, Map<String, dynamic> fields) =>
      _pb.collection('key_bundles').update(rowId, body: fields);

  @override
  Future<void> blankKeyBackup(String uid) => _pb.collection('users').update(
      uid, body: {'private_key_encrypted': '', 'private_key_salt': ''});

  @override
  Future<void Function()> subscribe(
    void Function(Map<String, dynamic>) onRow,
  ) async {
    final cancel = await _pb.collection('key_bundles').subscribe('*', (e) {
      final r = e.record;
      if (r != null && e.action != 'delete') onRow(r.toJson());
    });
    return () => unawaited(cancel());
  }
}

class _Checker implements ProofChecker {
  _Checker(this._c);
  final KbCrypto _c;

  @override
  bool xeddsa(List<int> pub, String msg, List<int> sig) {
    try {
      return _c.xeddsaVerify(Uint8List.fromList(pub), utf8.encode(msg), sig);
    } catch (_) {
      return false;
    }
  }

  @override
  bool ed25519(List<int> pub, String msg, List<int> sig) {
    try {
      return _c.resetVerify(Uint8List.fromList(pub), utf8.encode(msg), sig);
    } catch (_) {
      return false;
    }
  }
}

/// Settings (survive restarts; wiped with the database at sign-out).
const kOwnPrekeysSetting = 'own_prekeys'; // what this phone last published
const kOwnPrekeysTamperedSetting = 'own_prekeys_tampered';
const kNewPhoneSetting = 'identity_new_phone'; // sign-in on a new phone
const kLegacyStateSetting = 'legacy_state_sent'; // P6: last value written
const kOldKeyDeletedSetting = 'legacy_old_key_deleted'; // P6: user id

/// Signal P4, §8 and §10: this phone's identity key and prekeys, its
/// publishes through `/api/kb/identity`, the owner's self-check, and the
/// §8 table applied to every friend's `key_bundles` row.
class IdentityService {
  IdentityService({
    required this.db,
    required this.storage,
    required this.server,
    required this.signal,
    KbCrypto Function()? crypto,
    this.onLine,
    this.onPinsChanged,
    this.onNewToken,
    int Function()? nowMs,
  }) : _cryptoFactory = crypto ?? KbCrypto.new,
       _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final AppDatabase db;
  final SecureStorageService storage;
  final IdentityServer server;
  final SignalStore signal;
  final KbCrypto Function() _cryptoFactory;
  final int Function() _now;

  /// A chat line for [userId] of an [IdLine] kind.
  Future<void> Function(String userId, String kind)? onLine;

  /// After a sign-in: the history backup may still bring the pins that the
  /// sign-out wiped (wired by the repository).
  Future<bool> Function()? backupStillBrings;

  /// Pins changed: the envelope queue re-runs (held rows), sends retry.
  void Function(Set<String> userIds)? onPinsChanged;

  /// A reset or forced publish returned a new auth token: save it, clear
  /// `last_fcm_token` and register the push token again (B4).
  Future<void> Function(String token)? onNewToken;

  /// Signal P5 (§8): after this phone's own `reset` or `change` lands, a
  /// `key_update` step goes into each group with a chain.
  Future<void> Function()? onOwnKeysChanged;

  KbCrypto? _cryptoInstance;
  KbCrypto get crypto => _cryptoInstance ??= _cryptoFactory();

  final status = ValueNotifier<OwnIdentityStatus>(OwnIdentityStatus.unknown);

  /// The latest row seen per friend (session starts read their prekeys).
  final _bundles = <String, Map<String, dynamic>>{};
  void Function()? _unsubscribe;

  static const _week = 7 * 24 * 3600 * 1000;

  Future<String?> _uid() => storage.getCurrentUserId();
  static String _slot(String uid) => 'id3_identity_$uid';

  Future<OwnIdentity?> own() async {
    final uid = await _uid();
    return uid == null ? null : OwnIdentity.decode(await storage.read(key: _slot(uid)));
  }

  /// The reset public key derived from the recovery key (P3 slot).
  Future<String?> resetPub() async {
    final uid = await _uid();
    if (uid == null) return null;
    try {
      final raw = await storage.read(key: 'id3_reset_pub_$uid');
      return raw == null ? null : (jsonDecode(raw) as Map)['pub'] as String?;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic>? bundleOf(String userId) => _bundles[userId];

  int get _time => _now() ~/ 1000;

  static String proofMessage(
    String kind,
    String uid,
    String prev,
    String ik,
    String rk,
    int reg,
    int time,
  ) => 'kuchbhi-id-v1|$kind|$uid|$prev|$ik|$rk|$reg|$time';

  // ── This phone's keys ──

  Future<OwnIdentity> _newIdentity(String uid) async {
    final n = crypto.identityNew();
    final id = OwnIdentity(n.pair, n.registrationId, base64.encode(n.publicKey));
    await signal.wipeForNewIdentity();
    await storage.write(key: _slot(uid), value: id.encode());
    return id;
  }

  /// New prekeys: stored, the others retired (they open late first
  /// messages for 7 more days), and returned in the route's shape.
  Future<Map<String, dynamic>> _newPrekeys(OwnIdentity id) async {
    final rnd = Random.secure();
    final sid = 1 + rnd.nextInt(0xFFFFFE), kid = 1 + rnd.nextInt(0xFFFFFE);
    final p = crypto.prekeysNew(id.pair, sid, kid, _now());
    await db.transaction(() async {
      await signal.putPrekeys(sid, kid, p.signed.bytes, p.kyber.bytes, at: _now());
      await signal.retireOtherPrekeys(sid, kid, at: _now());
    });
    final out = {
      'signed_prekey': {
        'id': sid,
        'public': base64.encode(p.signedPublic),
        'signature': base64.encode(p.signedSignature),
      },
      'kyber_prekey': {
        'id': kid,
        'public': base64.encode(p.kyberPublic),
        'signature': base64.encode(p.kyberSignature),
      },
    };
    await db.settingsDao.setSetting(kOwnPrekeysSetting, jsonEncode(out));
    return out;
  }

  Map<String, dynamic> _prekeyFields(Map<String, dynamic> p) => {
    'spk_id': p['signed_prekey']['id'],
    'spk_pub': p['signed_prekey']['public'],
    'spk_sig': p['signed_prekey']['signature'],
    'kpk_id': p['kyber_prekey']['id'],
    'kpk_pub': p['kyber_prekey']['public'],
    'kpk_sig': p['kyber_prekey']['signature'],
  };

  Future<Map<String, dynamic>> _publish(
    String kind,
    String uid,
    String prev,
    OwnIdentity id,
    String rk, {
    required List<int> Function(String msg) sign,
    Map<String, dynamic>? prekeys,
  }) async {
    final msg = proofMessage(kind, uid, prev, id.publicKey, rk, id.registrationId, _time);
    final body = {
      'kind': kind,
      'proof_msg': msg,
      'proof': kind == 'forced' ? '' : base64.encode(sign(msg)),
      'identity_key': id.publicKey,
      'registration_id': id.registrationId,
      'reset_key': rk,
      ...?prekeys,
    };
    final row = await server.publish(body);
    final token = row['token'] as String?;
    if (token != null && token.isNotEmpty) await onNewToken?.call(token);
    status.value = OwnIdentityStatus.ok;
    return row;
  }

  /// At each start, after sign-in (§8, §10). Never throws: a failure leaves
  /// [status] and is retried at the next start.
  Future<OwnIdentityStatus> startUp() async {
    try {
      status.value = await _startUp();
    } catch (e) {
      debugPrint('[Identity] start-up step failed: $e');
    }
    return status.value;
  }

  Future<OwnIdentityStatus> _startUp() async {
    final uid = await _uid();
    if (uid == null || uid.isEmpty) return OwnIdentityStatus.unknown;
    final Map<String, dynamic>? row;
    try {
      row = await server.own(uid);
    } on ClientException catch (e) {
      // 404: the P4 migration isn't live yet. Anything else: offline.
      debugPrint('[Identity] key_bundles not readable (${e.statusCode})');
      return OwnIdentityStatus.unknown;
    }
    final local = await own();
    final rk = await resetPub();
    final serverIk = (row?['identity_key'] as String?) ?? '';
    final legacy = (row?['legacy_pub'] as String?) ?? '';
    final unlocked = row?['forced_unlock'] == true;

    if (serverIk.isEmpty) {
      // Switch day (an account from before P4) or sign-up's `first`.
      if (rk == null) return OwnIdentityStatus.needsRecoveryKey;
      final id = local ?? await _newIdentity(uid);
      final pre = await _newPrekeys(id);
      if (legacy.isEmpty) {
        await _publish('first', uid, '-', id, rk,
            sign: (m) => crypto.xeddsaSign(id.pair.bytes, utf8.encode(m)),
            prekeys: pre);
      } else {
        final old = await storage.getPrivateKey();
        if (old == null) return OwnIdentityStatus.needsRestore;
        await _publish('switch', uid, legacy, id, rk,
            sign: (m) => crypto.xeddsaSign(base64.decode(old), utf8.encode(m)),
            prekeys: pre);
      }
      await _syncFriendsSafe();
      return OwnIdentityStatus.ok;
    }

    if (local == null) {
      // §8 switch-day window: this phone never switched but the row already
      // shows a switch from its old key. Publish ours; the route refuses it
      // unless the operator opened the window, and the self-check asks.
      final old = await storage.getPrivateKey();
      if (legacy.isNotEmpty &&
          row?['proof_kind'] == 'switch' &&
          old != null &&
          rk != null &&
          !await _isNewPhoneReady()) {
        final id = await _newIdentity(uid);
        try {
          await _publish('switch', uid, legacy, id, rk,
              sign: (m) => crypto.xeddsaSign(base64.decode(old), utf8.encode(m)),
              prekeys: await _newPrekeys(id));
        } on IdentityRouteException catch (e) {
          if (e.code == 'not_allowed') return OwnIdentityStatus.needsOperator;
          rethrow;
        }
        await _syncFriendsSafe();
        return OwnIdentityStatus.ok;
      }
      // A new phone. The restore publishes `reset` with the typed key; with
      // no key, Start fresh makes one and waits for the operator (forced).
      if (unlocked && rk != null && await _isNewPhoneReady()) {
        final id = await _newIdentity(uid);
        await _publish('forced', uid, serverIk, id, rk,
            sign: (_) => const [], prekeys: await _newPrekeys(id));
        await db.settingsDao.deleteSetting(kNewPhoneSetting);
        return OwnIdentityStatus.ok;
      }
      return OwnIdentityStatus.needsRestore;
    }

    if (await _isNewPhoneReady()) {
      // Start fresh: our new identity waits for the operator, then goes
      // out as `forced` (never a switch: the old key isn't ours any more).
      if (!unlocked || rk == null) return OwnIdentityStatus.waitingForUnlock;
      try {
        await _publish('forced', uid, serverIk, local, rk,
            sign: (_) => const [], prekeys: await _newPrekeys(local));
      } on IdentityRouteException catch (e) {
        // Wrong digits stored: keep showing the code to read out again.
        if (e.code == 'not_allowed') return OwnIdentityStatus.waitingForUnlock;
        rethrow;
      }
      await db.settingsDao.deleteSetting(kNewPhoneSetting);
      await _syncFriendsSafe();
      return OwnIdentityStatus.ok;
    }

    if (serverIk != local.publicKey) {
      // §3 out-of-date phone: the server's row came from a valid reset that
      // chains from this phone's key: drop it and take the new-phone path.
      final msg = (row?['proof_msg'] as String?) ?? '';
      final parts = msg.split('|');
      if (row?['proof_kind'] == 'reset' &&
          parts.length == 8 &&
          parts[3] == local.publicKey &&
          rk != null &&
          _ed25519(row!['reset_key'] as String, msg, row['proof'] as String)) {
        await storage.delete(key: _slot(uid));
        await signal.wipeForNewIdentity();
        return OwnIdentityStatus.needsRestore;
      }
      if (unlocked && rk != null) return _republish(uid, row!, local, rk);
      return OwnIdentityStatus.needsOperator;
    }

    if (rk != null && row?['reset_key'] != rk) {
      if (unlocked) return _republish(uid, row!, local, rk);
      return OwnIdentityStatus.needsOperator;
    }

    await _prekeyCheck(row!, local);
    await _syncFriendsSafe();
    return OwnIdentityStatus.ok;
  }

  bool _ed25519(String pubB64, String msg, String sigB64) {
    try {
      return crypto.resetVerify(
        base64.decode(pubB64),
        utf8.encode(msg),
        base64.decode(sigB64),
      );
    } catch (_) {
      return false;
    }
  }

  /// Start fresh marks the phone ready for a forced publish (it has a new
  /// recovery key but no identity yet).
  Future<bool> _isNewPhoneReady() async =>
      await db.settingsDao.getSetting(kNewPhoneSetting) == 'forced';

  /// The operator opened the window (§8 switch-day window, §7 "without
  /// it"): a forged `switch` is replaced by the owner's own `switch` (friends
  /// check it against the old key); anything else by `forced`.
  Future<OwnIdentityStatus> _republish(
    String uid,
    Map<String, dynamic> row,
    OwnIdentity local,
    String rk,
  ) async {
    final legacy = (row['legacy_pub'] as String?) ?? '';
    final old = await storage.getPrivateKey();
    final pre = await _newPrekeys(local);
    // A switch only replaces a switch that isn't ours (friends refuse a
    // switch over an identity they pinned); our own key with a new reset
    // key goes out as forced.
    try {
      if (legacy.isNotEmpty &&
          row['proof_kind'] == 'switch' &&
          row['identity_key'] != local.publicKey &&
          old != null) {
        await _publish('switch', uid, legacy, local, rk,
            sign: (m) => crypto.xeddsaSign(base64.decode(old), utf8.encode(m)),
            prekeys: pre);
      } else {
        await _publish('forced', uid, (row['identity_key'] as String?) ?? '-',
            local, rk, sign: (_) => const [], prekeys: pre);
      }
    } on IdentityRouteException catch (e) {
      // Wrong digits stored: keep showing the code to read out again.
      if (e.code == 'not_allowed') return OwnIdentityStatus.needsOperator;
      rethrow;
    }
    return OwnIdentityStatus.ok;
  }

  /// §8 self-check and rotation: prekeys on the server must be the ones this
  /// phone published; a pair older than 7 days is replaced; retired pairs
  /// go 7 days after retirement, with their seen base keys.
  Future<void> _prekeyCheck(Map<String, dynamic> row, OwnIdentity local) async {
    final raw = await db.settingsDao.getSetting(kOwnPrekeysSetting);
    final mine = raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
    final ours = mine == null ? null : _prekeyFields(mine);
    final tampered = ours != null &&
        ours.entries.any((e) => '${row[e.key]}' != '${e.value}');
    final current = (await signal.allPrekeys())
        .where((p) => p.retiredAt == null)
        .firstOrNull;
    final stale = current == null || _now() - current.createdAt > _week;
    if (tampered) {
      await db.settingsDao.setSetting(kOwnPrekeysTamperedSetting, '1');
      debugPrint('[Identity] self-check: prekeys on the server changed');
    }
    if (tampered || stale || ours == null) {
      final fresh = await _newPrekeys(local);
      await server.updatePrekeys(row['id'] as String, _prekeyFields(fresh));
    }
    await signal.deleteRetiredBefore(_now() - _week);
  }

  /// Every sign-in on the same phone, and every restore: new prekeys (S6).
  Future<void> newPrekeysOnSignIn() async {
    final uid = await _uid();
    final local = await own();
    if (uid == null || local == null) return;
    try {
      final row = await server.own(uid);
      if (row == null || row['identity_key'] != local.publicKey) return;
      final fresh = await _newPrekeys(local);
      await server.updatePrekeys(row['id'] as String, _prekeyFields(fresh));
    } catch (e) {
      debugPrint('[Identity] prekeys after sign-in failed: $e');
    }
  }

  // ── Publishes started by screens (they hold the typed recovery key) ──

  /// A new phone after the restore (§8 reset): a new identity, signed with
  /// the reset key derived from the typed recovery key.
  Future<void> publishReset(String recoveryKey) async {
    final uid = await _uid();
    if (uid == null) throw StateError('no signed-in user');
    final row = await server.own(uid);
    final prev = (row?['identity_key'] as String?) ?? '';
    final rk = (row?['reset_key'] as String?) ?? '';
    if (prev.isEmpty || rk.isEmpty) {
      status.value = await _startUp(); // not switched yet: switch day instead
      return;
    }
    final id = await _newIdentity(uid);
    await _publish('reset', uid, prev, id, rk,
        sign: (m) => crypto.resetSign(recoveryKey, uid, utf8.encode(m)),
        prekeys: await _newPrekeys(id));
    // The route checked our signature against [rk], so it is our reset key;
    // keep it even if the history restore that also writes it failed (§3).
    await storage.write(
      key: 'id3_reset_pub_$uid',
      value: jsonEncode({'v': 1, 'pub': rk}),
    );
    await _syncFriendsSafe();    await _ownKeysChanged();
  }

  Future<void> _ownKeysChanged() async {
    try {
      await onOwnKeysChanged?.call();
    } catch (e) {
      debugPrint('[Identity] key updates in groups failed: $e');
    }
  }

  /// §7 with the current key: the new reset public key, signed by the
  /// current one. Before this phone has published (no row identity yet),
  /// switch day carries the new key instead and this does nothing.
  Future<bool> publishChange(String currentKey, String newResetPub) async {
    final uid = await _uid();
    final local = await own();
    if (uid == null || local == null) return false;
    final row = await server.own(uid);
    if (row == null || row['identity_key'] != local.publicKey) return false;
    await _publish('change', uid, local.publicKey, local, newResetPub,
        sign: (m) => crypto.resetSign(currentKey, uid, utf8.encode(m)));
    await _ownKeysChanged();
    return true;
  }

  /// §7 step 2 from the change screen: the reset key of [newKey], signed
  /// by the reset key of [currentKey]. Both keys stay inside this call.
  Future<bool> changeResetKey(String currentKey, String newKey) async {
    final uid = await _uid();
    if (uid == null) return false;
    final pub = base64.encode(crypto.recoveryDerive(newKey, uid).resetPublic);
    return publishChange(currentKey, pub);
  }

  /// True once this account has a reset key on the server (§7: from then on
  /// a change without the current key needs the operator).
  Future<bool> hasServerResetKey() async {
    final uid = await _uid();
    if (uid == null) return false;
    try {
      return (((await server.own(uid))?['reset_key'] as String?) ?? '').isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  // ── Signal P6: legacy cleanup (§10) ──────────────────────────────

  /// Writes `key_bundles.legacy_state` ([state] is `uploaded` or
  /// `backup_off`) with the time, once per value. The operator sets the
  /// legacy deletion date from these. Quiet on failure: the next call
  /// tries again.
  Future<void> writeLegacyState(String state) async {
    final uid = await _uid();
    if (uid == null) return;
    if (await db.settingsDao.getSetting(kLegacyStateSetting) == '$uid|$state') {
      return;
    }
    try {
      final row = await server.own(uid);
      // Before the P6 migration is live the field doesn't exist, and the
      // server drops unknown fields with a 200: write once it does.
      if (row == null || !row.containsKey('legacy_state')) return;
      await server.updatePrekeys(row['id'] as String, {
        'legacy_state': state,
        'legacy_state_at': DateTime.fromMillisecondsSinceEpoch(_now(),
                isUtc: true)
            .toIso8601String(),
      });
      await db.settingsDao.setSetting(kLegacyStateSetting, '$uid|$state');
    } catch (e) {
      debugPrint('[Identity] legacy_state write failed: $e');
    }
  }

  /// After the legacy deletion date: blanks this account's key backup on
  /// the server, then deletes the old X25519 key from this phone. While the
  /// old key is still here it waits for [keysSaved] (the pre-switch chat
  /// and group keys are in the vault and in the history backup, or backup
  /// is off). False means try again at the next start.
  Future<bool> deleteOldKey(Future<bool> Function() keysSaved) async {
    final uid = await _uid();
    if (uid == null) return false;
    if (await db.settingsDao.getSetting(kOldKeyDeletedSetting) == uid) {
      return true;
    }
    if (await storage.getPrivateKey() != null && !await keysSaved()) {
      return false;
    }
    try {
      // Server first: a blank that fails keeps the key, so it is retried.
      await server.blankKeyBackup(uid);
    } catch (e) {
      debugPrint('[Identity] key backup blank failed: $e');
      return false;
    }
    await storage.deleteKeyPair(includeGlobalCopy: true);
    await db.settingsDao.setSetting(kOldKeyDeletedSetting, uid);
    debugPrint('[Identity] old key deleted (legacy deletion date)');
    return true;
  }

  /// Start fresh (P4 open items): the next forced window publishes a new
  /// identity with the new recovery key's reset key.
  Future<void> startFresh() async {
    final uid = await _uid();
    if (uid == null) return;
    // The new identity exists now, so the person can read its digits to the
    // operator before the unlock (§4 forced_key); it goes out once unlocked.
    await _newIdentity(uid);
    await db.settingsDao.setSetting(kNewPhoneSetting, 'forced');
    status.value = OwnIdentityStatus.waitingForUnlock;
  }

  /// The 12 digits the person reads out to the operator for a forced
  /// change (§4 `forced_key`), as "1234 5678 9012"; null without both keys.
  Future<String?> unlockDigits() async {
    final uid = await _uid();
    final local = await own();
    final rk = await resetPub();
    if (uid == null || local == null || rk == null) return null;
    final d = forcedKeyDigits(uid, local.publicKey, rk);
    return '${d.substring(0, 4)} ${d.substring(4, 8)} ${d.substring(8)}';
  }

  // ── Friends (§8 table) ──

  Future<void> _syncFriendsSafe() async {
    try {
      await syncFriends();
    } catch (e) {
      debugPrint('[Identity] friends sync failed: $e');
    }
  }

  /// Reads every visible bundle and applies the §8 table to the pins.
  Future<void> syncFriends() async {
    final changed = <String>{};
    for (final row in await server.visible()) {
      if (await applyRow(row)) changed.add(row['user'] as String);
    }
    if (changed.isNotEmpty) onPinsChanged?.call(changed);
  }

  /// Starts the realtime subscription (once per session).
  Future<void> watch() async {
    _unsubscribe?.call();
    try {
      _unsubscribe = await server.subscribe((row) => unawaited(
        applyRow(row).then((c) {
          if (c) onPinsChanged?.call({row['user'] as String});
        }).catchError((Object e) {
          debugPrint('[Identity] bundle event failed: $e');
          return null;
        }),
      ));
    } catch (e) {
      debugPrint('[Identity] subscribe failed: $e');
    }
  }

  void stop() {
    _unsubscribe?.call();
    _unsubscribe = null;
    _bundles.clear();
    status.value = OwnIdentityStatus.unknown;
  }

  /// One row through the table. True when the pin changed.
  Future<bool> applyRow(Map<String, dynamic> row) async {
    final user = (row['user'] as String?) ?? '';
    if (user.isEmpty || user == await _uid()) return false;
    _bundles[user] = row;
    final old = await db.customSelect(
      'SELECT public_key FROM users_table WHERE id = ?',
      variables: [Variable.withString(user)],
    ).getSingleOrNull();
    final change = await db.contactKeys.observeIdentity(
      PublishedIdentity(
        userId: user,
        kind: (row['proof_kind'] as String?) ?? '',
        proofMsg: (row['proof_msg'] as String?) ?? '',
        proof: (row['proof'] as String?) ?? '',
        identityKey: (row['identity_key'] as String?) ?? '',
        resetKey: (row['reset_key'] as String?) ?? '',
        legacyPub: (row['legacy_pub'] as String?) ?? '',
      ),
      _Checker(crypto),
      serverOldKey: old?.read<String?>('public_key'),
      backupStillBrings: backupStillBrings,
    );
    switch (change) {
      case IdentityChange.none:
        return false;
      case IdentityChange.first:
      case IdentityChange.changed:
        break;
      case IdentityChange.switched:
        await signal.deleteSession(user);
        await onLine?.call(user, IdLine.switched);
      case IdentityChange.reset:
        await signal.deleteSession(user);
        await onLine?.call(user, IdLine.reset);
      case IdentityChange.forced:
        await signal.deleteSession(user);
        await onLine?.call(user, IdLine.forced);
      case IdentityChange.quiet:
        await onLine?.call(user, IdLine.quiet);
    }
    return true;
  }

  /// The security code screen verified [userId] in person against the
  /// server's current keys: pin them (clears a forced block and a quiet line).
  Future<void> verifyInPerson(String userId) async {
    final row = _bundles[userId];
    if (row == null) return;
    final t = ((row['proof_msg'] as String?) ?? '').split('|');
    await db.contactKeys.verifyIdentity(
      userId,
      row['identity_key'] as String,
      row['reset_key'] as String,
      t.length == 8 ? int.tryParse(t[7]) ?? 0 : 0,
    );
    await signal.deleteSession(userId);
    onPinsChanged?.call({userId});
  }

  /// "Copy diagnostics" (§8): counts and 8-character hash prefixes only.
  Future<String> diagnostics(String userId) async {
    String h(String? s) => s == null || s.isEmpty
        ? '-'
        : _hex(const DartSha256().hashSync(utf8.encode(s)).bytes).substring(0, 8);
    final pin = await db.contactKeys.get(userId);
    final row = _bundles[userId];
    final me = await own();
    final counts = await signal.counts();
    return [
      'kuch bhi diagnostics',
      'status: ${status.value.name}',
      'me: ik ${h(me?.publicKey)} rk ${h(await resetPub())}',
      'pin: ik ${h(pin?.identityKey)} rk ${h(pin?.resetKey)} '
          'state ${pin?.idState ?? '-'} verified ${pin?.verified ?? false} '
          'old ${h(pin?.key)}',
      'server: kind ${row?['proof_kind'] ?? '-'} ik ${h(row?['identity_key'] as String?)} '
          'rk ${h(row?['reset_key'] as String?)}',
      'session: ${await signal.getSession(userId) != null}',
      for (final e in counts.entries) '${e.key}: ${e.value}',
    ].join('\n');
  }

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
}
