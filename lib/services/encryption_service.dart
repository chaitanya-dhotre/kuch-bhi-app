import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/crypto/kb_crypto.dart';
import '../core/crypto/legacy_crypto.dart';
import '../core/network/pocketbase_client.dart';
import '../core/utils/recovery_key.dart';
import '../data/local/database/app_database.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import 'app_config_service.dart';

class EncryptResult {
  const EncryptResult({required this.ciphertext, required this.iv});
  final String ciphertext;
  final String iv;
}

/// Thrown when a message cannot be encrypted because the peer's key is
/// not yet available. Callers MUST treat this as a hard failure and keep
/// the message pending — never fall back to a zero/placeholder key.
class MissingKeyException implements Exception {
  const MissingKeyException(this.message);
  final String message;
  @override
  String toString() => 'MissingKeyException: $message';
}

/// The server answered and no group-key version opened for this device key
/// pair. Retrying cannot help until a new version arrives (G1).
class NoGroupKeyException extends MissingKeyException {
  const NoGroupKeyException(super.message);
}

/// The contact's server key differs from the pinned one and the user has
/// not accepted it (audit F3). A [MissingKeyException], so every send path
/// holds the message instead of failing it.
class KeyChangedException extends MissingKeyException {
  const KeyChangedException(super.message, {required this.userId});
  final String userId;
}

/// [EncryptionService.restorePrivateKey]'s outcome. Offline is a throw.
enum RestoreResult { restored, restoredLegacy, wrongSecret, noBackup, unsupported }

/// What the server holds for an account: nothing, a legacy 6-digit-PIN
/// backup (v1), or a recovery-key backup (v2 or newer).
enum BackupKind { none, legacy, current }

/// K3: the backup writer refused, because the device key isn't the public
/// key the account publishes.

class KeyMismatchException implements Exception {
  const KeyMismatchException();
}

/// A request that never got an answer: offline, dropped or timed out.
bool isUnreachableError(Object e) =>
    (e is ClientException && e.statusCode == 0) || e is TimeoutException;

// ─────────────────────────────────────────────────────────────────────────
// Isolate entry points. All heavy crypto (AES-GCM, X25519 ECDH, HKDF,
// PBKDF2) runs off the UI isolate via compute(). Args/results are plain
// JSON-sendable maps (List<int>/String) so they cross the isolate boundary.
// ─────────────────────────────────────────────────────────────────────────

Future<Map<String, String>> _isoEncrypt(Map<String, dynamic> args) async {
  final aes = AesGcm.with256bits();
  final key = await aes.newSecretKeyFromBytes(
    (args['key'] as List).cast<int>(),
  );
  final nonce = aes.newNonce();
  final aad = args['aad'] as String?;
  final box = await aes.encrypt(
    utf8.encode(args['plaintext'] as String),
    secretKey: key,
    nonce: nonce,
    aad: aad == null ? const <int>[] : utf8.encode(aad),
  );
  final combined = <int>[...box.cipherText, ...box.mac.bytes];
  return {'ciphertext': base64.encode(combined), 'iv': base64.encode(nonce)};
}

/// Encrypts raw bytes (for media). Returns base64 ciphertext (incl. MAC) + iv.
Future<Map<String, String>> _isoEncryptBytes(Map<String, dynamic> args) async {
  final aes = AesGcm.with256bits();
  final key = await aes.newSecretKeyFromBytes(
    (args['key'] as List).cast<int>(),
  );
  // Signal P1: a media retry passes its stored nonce so the upload has the
  // same bytes and hash as the envelope promised.
  final given = args['nonce'] as List?;
  final nonce = given == null ? aes.newNonce() : given.cast<int>();
  final box = await aes.encrypt(
    (args['bytes'] as List).cast<int>(),
    secretKey: key,
    nonce: nonce,
  );
  // Bytes, not a plain list: for a 70 MB video that took 1.7 GB of memory
  // instead of 0.6.
  final combined = (BytesBuilder(copy: false)
        ..add(box.cipherText)
        ..add(box.mac.bytes))
      .takeBytes();
  return {'ciphertext': base64.encode(combined), 'iv': base64.encode(nonce)};
}

/// Batch-decrypts many ciphertexts with one key in a single isolate hop.
/// Input: {'key': List<int>, 'items': [{'id','ciphertext','iv'}...]}.
/// Output: {id: plaintext-or-null}.
Future<Map<String, String?>> _isoDecryptBatch(Map<String, dynamic> args) async {
  final aes = AesGcm.with256bits();
  final keyBytes = (args['key'] as List).cast<int>();
  final items = (args['items'] as List).cast<Map>();
  final out = <String, String?>{};
  // A 32-byte key is required. When the key isn't available yet (e.g. history
  // restore before the peer key syncs) we get an empty/short list — return all
  // nulls so the ciphertext is cached and re-decrypted later, never crash.
  if (keyBytes.length != 32) {
    for (final it in items) {
      out[it['id'] as String] = null;
    }
    return out;
  }
  final key = await aes.newSecretKeyFromBytes(keyBytes);
  for (final it in items) {
    final id = it['id'] as String;
    try {
      final nonce = base64.decode(it['iv'] as String);
      final all = base64.decode(it['ciphertext'] as String);
      final ct = all.sublist(0, all.length - 16);
      final mac = Mac(all.sublist(all.length - 16));
      final aad = it['aad'] as String?;
      final clear = await aes.decrypt(
        SecretBox(ct, nonce: nonce, mac: mac),
        secretKey: key,
        aad: aad == null ? const <int>[] : utf8.encode(aad),
      );
      out[id] = utf8.decode(clear);
    } catch (_) {
      out[id] = null;
    }
  }
  return out;
}

/// [EncryptionService.decryptBody] without the hop to another isolate, for a
/// notification's one short text.
Future<String?> openBody(String ciphertext, String iv, List<int> contentKey,
        String recordId) async =>
    (await _isoDecryptBatch({
      'key': contentKey,
      'items': [
        {'id': '_', 'ciphertext': ciphertext, 'iv': iv, 'aad': recordId},
      ],
    }))['_'];

/// Decrypts raw bytes (for media). Returns the clear bytes, or null on failure.
Future<List<int>?> _isoDecryptBytes(Map<String, dynamic> args) async {
  try {
    final aes = AesGcm.with256bits();
    final key = await aes.newSecretKeyFromBytes(
      (args['key'] as List).cast<int>(),
    );
    final nonce = base64.decode(args['iv'] as String);
    final all = (args['bytes'] as List).cast<int>();
    final ct = all.sublist(0, all.length - 16);
    final mac = Mac(all.sublist(all.length - 16));
    final clear = await aes.decrypt(
      SecretBox(ct, nonce: nonce, mac: mac),
      secretKey: key,
    );
    return clear;
  } catch (_) {
    return null;
  }
}


/// PBKDF2-HMAC-SHA256 (100k iterations) → 32-byte key from a PIN + salt.
Future<List<int>> _isoPbkdf2(Map<String, dynamic> args) async {
  final pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: args['iterations'] as int,
    bits: 256,
  );
  final key = await pbkdf2.deriveKeyFromPassword(
    password: args['pin'] as String,
    nonce: (args['salt'] as List).cast<int>(),
  );
  return key.extractBytes();
}

class EncryptionService with LegacyCrypto {
  EncryptionService(this._storage, this._pbClient);
  final SecureStorageService _storage;
  final PocketBaseClient _pbClient;

  PocketBase get _pb => _pbClient.pb;

  @override
  SecureStorageService get legacyStorage => _storage;
  @override
  PocketBase get legacyPb => _pb;
  @override
  Future<SimpleKeyPairData?> readOldKeyPair() => _readKeyPair();

  /// Signal P6 (§10): the legacy deletion date has passed. Wired to
  /// [AppConfigService.legacyDatePassed]; bare services say no.
  bool Function() legacyDatePassed = _never;
  static bool _never() => false;

  /// The Rust library, for the reset-key checks (P6). Tests replace it.
  KbCrypto Function() kbCrypto = KbCrypto.new;

  /// Signal P6: this phone holds its identity key (`id3_identity_<uid>`).
  /// After the legacy deletion date that, not the old key, means set up.
  Future<bool> hasIdentityKey() async {
    final uid = await _storage.getCurrentUserId();
    return uid != null && await _storage.read(key: 'id3_identity_$uid') != null;
  }

  /// True when [recoveryKey] gives the reset public key [resetPubB64].
  bool _givesResetKey(String recoveryKey, String userId, String resetPubB64) {
    final key = parseRecoveryKey(recoveryKey);
    if (key == null || resetPubB64.isEmpty) return false;
    return base64.encode(kbCrypto().recoveryDerive(key, userId).resetPublic) ==
        resetPubB64;
  }

  /// Signal P6 (decision 2026-12-20): with the key backup blanked after the
  /// legacy deletion date, a typed recovery key is checked against the
  /// account's reset key on the server. Null when the account has none.
  Future<RestoreResult?> _checkByServerResetKey(
      String secret, String userId) async {
    final ResultList<RecordModel> rows;
    try {
      rows = await _pb.collection('key_bundles').getList(
            perPage: 1,
            filter: _pb.filter('user = {:u}', {'u': userId}),
            fields: 'reset_key',
          );
    } on ClientException catch (e) {
      if (e.statusCode == 404) return null; // no key_bundles: no reset key
      rethrow; // offline is an error to show (K3), not a wrong key
    }
    final server =
        rows.items.isEmpty ? '' : rows.items.first.getStringValue('reset_key');
    if (server.isEmpty) return null;
    return _givesResetKey(secret, userId, server)
        ? RestoreResult.restored
        : RestoreResult.wrongSecret;
  }

  static final _x25519 = X25519();
  static final _aesGcm = AesGcm.with256bits();

  // ── Key pair ──────────────────────────────────────────────────

  /// False while a restore is pending (no device key pair yet). Read-only.
  Future<bool> hasDeviceKeyPair() async =>
      await _storage.getPrivateKey() != null;

  /// The stored device key pair, or null. Read-only: decrypt/derive paths use
  /// this, because a key created during sign-in sync hides the Backup PIN
  /// restore (K1). Only first-time setup (getPublicKeyBase64) may create one.
  Future<SimpleKeyPairData?> _readKeyPair() async {
    final privB64 = await _storage.getPrivateKey();
    final pubB64 = await _storage.getLocalPublicKey();
    if (privB64 == null) return null;
    if (pubB64 == null) {
      // Crash between restore's two writes: the public half follows from the seed.
      return (await _x25519.newKeyPairFromSeed(base64.decode(privB64))).extract();
    }
    return SimpleKeyPairData(
      base64.decode(privB64),
      publicKey: SimplePublicKey(
        base64.decode(pubB64),
        type: KeyPairType.x25519,
      ),
      type: KeyPairType.x25519,
    );
  }

  Future<SimpleKeyPairData> getOrCreateKeyPair() async {
    final existing = await _readKeyPair();
    if (existing != null) return existing;

    // Generate fresh key pair.
    final keyPair = await _x25519.newKeyPair();
    final privBytes = await keyPair.extractPrivateKeyBytes();
    final pubKey = await keyPair.extractPublicKey();

    await _storage.savePrivateKey(base64.encode(privBytes));
    await _storage.saveLocalPublicKey(base64.encode(pubKey.bytes));

    return SimpleKeyPairData(
      privBytes,
      publicKey: pubKey,
      type: KeyPairType.x25519,
    );
  }

  Future<String> getPublicKeyBase64() async {
    final kp = await getOrCreateKeyPair();
    final pub = await kp.extractPublicKey();
    return base64.encode(pub.bytes);
  }


  // ── Encrypt ───────────────────────────────────────────────────

  @override
  Future<EncryptResult> encryptMessage(
    String plaintext,
    List<int> keyBytes,
  ) async {
    final res = await compute(_isoEncrypt, {
      'plaintext': plaintext,
      'key': keyBytes,
    });
    return EncryptResult(ciphertext: res['ciphertext']!, iv: res['iv']!);
  }

  /// Encrypts raw bytes (media) off the UI isolate. [nonce] reuses a stored
  /// nonce (signal P1 media retry); null makes a fresh one.
  Future<EncryptResult> encryptBytes(
    List<int> bytes,
    List<int> keyBytes, {
    List<int>? nonce,
  }) async {
    final res = await compute(_isoEncryptBytes, {
      'bytes': bytes,
      'key': keyBytes,
      'nonce': nonce,
    });
    return EncryptResult(ciphertext: res['ciphertext']!, iv: res['iv']!);
  }

  // ── Signal P1: content keys and scheme-1 envelopes (§2 "Formats") ─────


  /// A fresh random 32-byte content key for one message.
  List<int> newContentKey() =>
      List<int>.generate(32, (_) => Random.secure().nextInt(256));

  /// Body under a content key: AES-256-GCM, random nonce in `iv`, the UTF-8
  /// record id as associated data.
  Future<EncryptResult> encryptBody(
    String plaintext,
    List<int> contentKey,
    String recordId,
  ) async {
    final res = await compute(_isoEncrypt, {
      'plaintext': plaintext,
      'key': contentKey,
      'aad': recordId,
    });
    return EncryptResult(ciphertext: res['ciphertext']!, iv: res['iv']!);
  }

  Future<String?> decryptBody(
    String ciphertext,
    String iv,
    List<int> contentKey,
    String recordId,
  ) async {
    final out = await decryptBatch(contentKey, [
      {'id': '_', 'ciphertext': ciphertext, 'iv': iv, 'aad': recordId},
    ]);
    return out['_'];
  }


  // ── Decrypt ───────────────────────────────────────────────────

  Future<String?> decryptMessage(
    String ciphertext,
    String iv,
    List<int> keyBytes,
  ) async {
    final out = await decryptBatch(keyBytes, [
      {'id': '_', 'ciphertext': ciphertext, 'iv': iv},
    ]);
    return out['_'];
  }

  /// Batch-decrypts many {id, ciphertext, iv} entries with one key in a
  /// single isolate hop. Returns {id: plaintext-or-null}.
  @override
  Future<Map<String, String?>> decryptBatch(
    List<int> keyBytes,
    List<Map<String, String>> items,
  ) async {
    if (items.isEmpty) return {};
    return compute(_isoDecryptBatch, {'key': keyBytes, 'items': items});
  }

  /// Decrypts raw media bytes off the UI isolate. Null on failure.
  Future<List<int>?> decryptBytes(
    List<int> bytes,
    String iv,
    List<int> keyBytes,
  ) async {
    return compute(_isoDecryptBytes, {
      'bytes': bytes,
      'iv': iv,
      'key': keyBytes,
    });
  }

  // ── Key backup (recovery key) ──────────────────────────────────
  // Note: Drift AppSettingsTable (including 'pin_backup_skipped' setting) is wiped on reinstall.
  // This is correct as it forces a new PIN setup or key restoration for security.

  // SECURITY: the private key is backed up on the user's PocketBase record,
  // which an owner-only hook hides from other accounts. Anyone holding a
  // copy can guess offline, so only the v2 format is ever written:
  //   v2 = "v2:" + base64(nonce‖ct‖tag), AES-GCM under HKDF-SHA256 of a
  //        generated 125-bit recovery key, AAD bound to the user id.
  //   v1 = unprefixed, PBKDF2-100k of a 6-digit PIN (legacy, read-only:
  //        one GPU guesses it in seconds).
  // [backupPrivateKey] is the only writer, and it refuses to back up a key
  // that isn't the account's published one (K3).

  static const _v2Info = 'kuch_bhi key backup v2';

  static Future<SecretKey> _v2Key(String recoveryKey, List<int> salt) =>
      Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(ascii.encode(recoveryKey)),
        nonce: salt,
        info: utf8.encode(_v2Info),
      );

  static List<int> _v2Aad(String userId) => utf8.encode('$_v2Info $userId');

  Future<void> backupPrivateKey(String recoveryKey) async {
    final key = parseRecoveryKey(recoveryKey);
    if (key == null) throw ArgumentError('Not a recovery key.');
    // Signal P6: after the legacy deletion date there is no old key to keep.
    if (legacyDatePassed()) return;
    final userId = await _storage.getCurrentUserId();
    if (userId == null) {
      throw Exception('[Enc] No current user ID stored locally.');
    }

    final privB64 = await _storage.getPrivateKey();
    if (privB64 == null) {
      // Set up without an old key (a phone that lost it before the date).
      if (await hasIdentityKey()) return;
      throw Exception('[Enc] No local private key to backup.');
    }
    final privBytes = base64.decode(privB64);

    // K3: back up only the key peers encrypt to. Fresh read, never a cache.
    final devicePub = await (await _x25519.newKeyPairFromSeed(privBytes))
        .extractPublicKey();
    final record = await _pb.collection('users').getOne(userId);
    final serverPub = record.getStringValue('public_key');
    if (serverPub.isNotEmpty && serverPub != base64.encode(devicePub.bytes)) {
      throw const KeyMismatchException();
    }

    final rng = Random.secure();
    final salt = List<int>.generate(16, (_) => rng.nextInt(256));
    final nonce = _aesGcm.newNonce();
    final box = await _aesGcm.encrypt(
      privBytes,
      secretKey: await _v2Key(key, salt),
      nonce: nonce,
      aad: _v2Aad(userId),
    );

    // One update: blob and salt land together or not at all.
    await _pb.collection('users').update(userId, body: {
      'private_key_encrypted':
          'v2:${base64.encode([...nonce, ...box.cipherText, ...box.mac.bytes])}',
      'private_key_salt': base64.encode(salt),
    });

    debugPrint('[Enc] Private key backed up to PocketBase (v2)');
  }

  /// Decrypts the backup with [secret] (a recovery key, or a legacy 6-digit
  /// PIN for a v1 blob) and installs it as the device key. The blob's format
  /// picks how [secret] is read. Throws when the record can't be read (K3:
  /// offline is an error to show, not a wrong secret).
  Future<RestoreResult> restorePrivateKey(String secret) async {
    final userId = await _storage.getCurrentUserId();
    if (userId == null) {
      throw Exception('[Enc] No current user ID stored locally.');
    }

    final userRecord = await _pb.collection('users').getOne(userId);
    final blob = userRecord.getStringValue('private_key_encrypted');
    final saltB64 = userRecord.getStringValue('private_key_salt');
    if (blob.isEmpty || saltB64.isEmpty) {
      // Signal P6: blank on purpose after the legacy deletion date. The
      // typed key is checked against the reset key and nothing is installed;
      // the history backup and the reset publish follow.
      final byReset = await _checkByServerResetKey(secret, userId);
      if (byReset != null) return byReset;
      debugPrint('[Enc] No backup exists on PocketBase for user: $userId');
      return RestoreResult.noBackup;
    }

    final version = RegExp(r'^v(\d+):').firstMatch(blob)?.group(1);
    if (version != null && version != '2') return RestoreResult.unsupported;

    final List<int> clear;
    try {
      final salt = base64.decode(saltB64);
      if (version == '2') {
        final key = parseRecoveryKey(secret);
        if (key == null) return RestoreResult.wrongSecret;
        clear = await _openBackup(
          base64.decode(blob.substring(3)),
          await _v2Key(key, salt),
          aad: _v2Aad(userId),
        );
      } else {
        // v1: PBKDF2-HMAC-SHA256 off the UI isolate (seconds on slow phones).
        final keyBytes = await compute(_isoPbkdf2, {
          'pin': secret.trim(),
          'salt': salt,
          'iterations': 100000,
        });
        clear = await _openBackup(
          base64.decode(blob),
          await _aesGcm.newSecretKeyFromBytes(keyBytes),
        );
      }
    } on SecretBoxAuthenticationError {
      // Only a failed tag means a wrong secret (or a tampered / moved blob);
      // a malformed record throws, so it isn't retyped forever.
      debugPrint('[Enc] Backup did not open: wrong secret');
      return RestoreResult.wrongSecret;
    }

    // Store private key in secure storage
    await _storage.savePrivateKey(base64.encode(clear));

    // Re-derive the matching public key. For X25519 the 32-byte private
    // scalar IS the seed accepted by newKeyPairFromSeed, so this
    // reproduces the exact public key that is stored on the server.
    final kp = await _x25519.newKeyPairFromSeed(clear);
    final pubKey = await kp.extractPublicKey();
    await _storage.saveLocalPublicKey(base64.encode(pubKey.bytes));

    // Re-publish the restored public key: the server's copy may have been
    // replaced by a regenerate-on-mismatch during an account switch, and
    // without re-publishing here the login-time mismatch guard would drop
    // the just-restored keypair (and group_keys rows would stay
    // unwrappable). Restore is a rollback to the account's ORIGINAL key —
    // peers' existing DM derivations stay valid.
    try {
      // Signal P6: nothing writes `users.public_key` after the date.
      if (!legacyDatePassed()) {
        await _pb
            .collection('users')
            .update(userId, body: {'public_key': base64.encode(pubKey.bytes)});
      }
    } catch (e) {
      debugPrint('[Enc] Restored pubkey re-upload failed: $e');
    }

    // Invalidate all cached derived keys so they get re-derived with the
    // restored private key. Cover every prefix the app actually uses.
    await _storage.clearAllConversationKeys();
    clearAllGroupKeyCache(); // C: disk wipe must evict the RAM map too

    debugPrint(
      '[Enc] Private key successfully restored and cached keys cleared',
    );
    return version == null
        ? RestoreResult.restoredLegacy
        : RestoreResult.restored;
  }

  /// App lock's Forgot PIN: opens the backup with [secret] exactly as
  /// [restorePrivateKey] does, then stops. Writes nothing (no storage, no
  /// server, no cache). Throws when the record can't be read.
  // Duplicates restorePrivateKey's open on purpose so that path stays
  // byte-identical (app lock spec J1, follow-up F-a).
  Future<RestoreResult> checkBackupSecret(String secret) async {
    final userId = await _storage.getCurrentUserId();
    if (userId == null) {
      throw Exception('[Enc] No current user ID stored locally.');
    }

    // Signal P6 (§10): after the legacy deletion date (or once the old key
    // is gone), the typed key's reset key is compared with the one this
    // phone keeps. No network, nothing written.
    if (legacyDatePassed() || await _readKeyPair() == null) {
      final raw = await _storage.read(key: 'id3_reset_pub_$userId');
      final pub = raw == null
          ? null
          : (jsonDecode(raw) as Map<String, dynamic>)['pub'] as String?;
      if (pub != null) {
        return _givesResetKey(secret, userId, pub)
            ? RestoreResult.restored
            : RestoreResult.wrongSecret;
      }
    }

    final userRecord = await _pb.collection('users').getOne(userId);
    final blob = userRecord.getStringValue('private_key_encrypted');
    final saltB64 = userRecord.getStringValue('private_key_salt');
    if (blob.isEmpty || saltB64.isEmpty) return RestoreResult.noBackup;

    final version = RegExp(r'^v(\d+):').firstMatch(blob)?.group(1);
    if (version != null && version != '2') return RestoreResult.unsupported;

    final List<int> clear;
    try {
      final salt = base64.decode(saltB64);
      if (version == '2') {
        final key = parseRecoveryKey(secret);
        if (key == null) return RestoreResult.wrongSecret;
        clear = await _openBackup(
          base64.decode(blob.substring(3)),
          await _v2Key(key, salt),
          aad: _v2Aad(userId),
        );
      } else {
        final keyBytes = await compute(_isoPbkdf2, {
          'pin': secret.trim(),
          'salt': salt,
          'iterations': 100000,
        });
        clear = await _openBackup(
          base64.decode(blob),
          await _aesGcm.newSecretKeyFromBytes(keyBytes),
        );
      }
    } on SecretBoxAuthenticationError {
      return RestoreResult.wrongSecret;
    }

    clear.fillRange(0, clear.length, 0);
    return version == null
        ? RestoreResult.restoredLegacy
        : RestoreResult.restored;
  }

  /// Signal P3 (§7, §10): true when [recoveryKey] opens this account's
  /// recovery-key (`v2:`) backup. Changes nothing. A PIN backup never
  /// matches: it has no current recovery key. Throws when offline.
  Future<bool> checkCurrentRecoveryKey(String recoveryKey) async =>
      parseRecoveryKey(recoveryKey) != null &&
      await checkBackupSecret(recoveryKey) == RestoreResult.restored;

  /// nonce 12 ‖ ciphertext ‖ GCM tag 16 → plaintext; throws on a bad tag.
  Future<List<int>> _openBackup(List<int> bytes, SecretKey key,
      {List<int> aad = const []}) {
    if (bytes.length < 12 + 16) throw const FormatException('short backup');
    final rest = bytes.sublist(12);
    return _aesGcm.decrypt(
      SecretBox(
        rest.sublist(0, rest.length - 16),
        nonce: bytes.sublist(0, 12),
        mac: Mac(rest.sublist(rest.length - 16)),
      ),
      secretKey: key,
      aad: aad,
    );
  }

  Future<void> generateAndBackupNewKey(String pin) async {
    final userId = await _storage.getCurrentUserId();
    if (userId == null) {
      throw Exception('[Enc] No current user ID stored locally.');
    }
    // Signal P6: after the legacy deletion date no old key is made and
    // `users.public_key` isn't written; Start fresh makes only the identity.
    if (legacyDatePassed()) return;

    // Generate fresh key pair
    final keyPair = await _x25519.newKeyPair();
    final privBytes = await keyPair.extractPrivateKeyBytes();
    final pubKey = await keyPair.extractPublicKey();

    // Upload first (K3): offline, this throws before the device holds a key
    // the server never saw (a cold start would then route that key to keyOk).
    await _pb
        .collection('users')
        .update(userId, body: {'public_key': base64.encode(pubKey.bytes)});

    // Store in Secure Storage
    await _storage.savePrivateKey(base64.encode(privBytes));
    await _storage.saveLocalPublicKey(base64.encode(pubKey.bytes));

    // Backup the new key with the new PIN
    await backupPrivateKey(pin);

    // Clear all cached conversation keys
    await _storage.clearAllConversationKeys();
    clearAllGroupKeyCache(); // C: disk wipe must evict the RAM map too

    debugPrint(
      '[Enc] Generated, uploaded, and backed up fresh key pair; cleared cached conversation keys.',
    );
  }

  /// Backup PIN setup (not Start Fresh). Backs up the device key; with no
  /// key (K3: key init skips generation while the backup state is unknown)
  /// it creates one only on a CONFIRMED "no backup". Otherwise it writes
  /// nothing and the caller's re-route sends the user to Restore or to the
  /// splash re-check.
  Future<void> backupOrCreateKey(String pin) async {
    if (await hasLocalPrivateKey()) return backupPrivateKey(pin);
    final userId = await _storage.getCurrentUserId();
    if (userId == null) {
      throw Exception('[Enc] No current user ID stored locally.');
    }
    final hasBackup = await tryHasPocketBaseBackup(userId);
    if (hasBackup == null) {
      throw Exception("Can't reach the server. Check your connection.");
    }
    if (!hasBackup) await generateAndBackupNewKey(pin);
  }

  Future<bool> hasLocalPrivateKey() async {
    final priv = await _storage.getPrivateKey();
    return priv != null && priv.isNotEmpty;
  }

  /// P6 (user report 2026-10-11): TRI-STATE backup check — `true`/`false`
  /// when the server answers, `null` when the check could not run (offline,
  /// server down, ANY error incl. a 403). The old catch-all `false` conflated
  /// "unreachable" with "no backup": it routed set-up users into Backup-PIN
  /// setup offline, and let key init upload a new public key over a backed-up
  /// one on a sign-in blip (K3). Treat `null` as "unknown", never as "no".
  Future<bool?> tryHasPocketBaseBackup(String userId) async {
    final kind = await tryGetBackupKind(userId);
    return kind == null ? null : kind != BackupKind.none;
  }

  /// Tri-state like [tryHasPocketBaseBackup]: null on ANY error.
  Future<BackupKind?> tryGetBackupKind(String userId) async {
    try {
      final userRecord = await _pb.collection('users').getOne(userId);
      final encrypted = userRecord.getStringValue('private_key_encrypted');
      if (encrypted.isNotEmpty) {
        return RegExp(r'^v\d+:').hasMatch(encrypted)
            ? BackupKind.current
            : BackupKind.legacy;
      }
      // A blank key backup (blanked after the legacy deletion date, or by a
      // test-date build) still means "has a recovery key" when the account's
      // key bundle holds a reset key: route to Restore, never make a new key.
      final ResultList<RecordModel> rows;
      try {
        rows = await _pb.collection('key_bundles').getList(
              perPage: 1,
              filter: _pb.filter('user = {:u}', {'u': userId}),
              fields: 'reset_key',
            );
      } on ClientException catch (e) {
        // No key_bundles: no reset key.
        if (e.statusCode == 404) return BackupKind.none;
        rethrow;
      }
      return rows.items.isNotEmpty &&
              rows.items.first.getStringValue('reset_key').isNotEmpty
          ? BackupKind.current
          : BackupKind.none;
    } catch (e) {
      debugPrint('[Enc] backup kind check failed (unknown): $e');
      return null;
    }
  }
}

final encryptionServiceProvider = Provider<EncryptionService>((ref) {
  final storage = ref.read(secureStorageProvider);
  return EncryptionService(storage, ref.read(pocketbaseClientProvider))
    ..legacyDatePassed = () {
      try {
        return ref.read(appConfigProvider).legacyDatePassed;
      } catch (_) {
        return false; // widget tests without a server
      }
    }
    // Read the database lazily: tests that never walk group keys need no db.
    ..acceptedWrapperKeys = (wrapperId, serverKey) => ref
        .read(appDatabaseProvider)
        .contactKeys
        .keysForWrapper(
          wrapperId,
          serverKey,
          myLocalKey: storage.getLocalPublicKey,
        );
});
