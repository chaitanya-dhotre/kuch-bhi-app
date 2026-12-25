import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../../data/local/secure_storage/secure_storage_service.dart';
import 'decrypt_pass.dart';

/// The device sealing key (signal-protocol.md §3, D-2): the ONE local key
/// that seals every secret Drift column (content keys, media keys) with
/// AES-256-GCM and a random nonce per value ([seal] / [open]). It never
/// leaves the phone, and sign-out wipes it with everything it sealed.
///
/// Before signal P1 it was only the device-local outbox key (P8, user
/// ruling): the key that wrapped a message body at enqueue time when the
/// conversation's GROUP key did not resolve yet. Rows written then keep a
/// `key_id` starting with `device:` (`device_sealed`) and still drain.
///
/// WHY THIS EXISTS
/// A `decrypt_state='ready'` row is sealed under the conversation key, so a
/// kill loses nothing (C1: the ciphertext is durable). A KEYLESS enqueue
/// used to store the interim `__pending__` marker and keep the plaintext
/// only in the in-memory body cache — a force-stop then destroyed the only
/// copy, so the outbox "never loses a send" contract (spec §5.2) was broken
/// for exactly that path.
///
/// The user ruling resolves it: §3 forbids durable PLAINTEXT, not durable
/// SEALED text. This key wraps the pending body, so the outbox row survives
/// a kill with no plaintext at rest, and the drain re-encrypts to the group
/// key the moment it arrives.
///
/// WHERE THE KEY LIVES
/// Secure storage, through the app's EXISTING [SecureStorageService] — the
/// same mechanism that already holds `private_key_<uid>`, `group_key_<convId>`
/// and `contact_key_*` (§11: "keys remain in secure storage"). No new crypto
/// dependency: the key feeds [EncryptionService.encryptMessage] (AES-256-GCM)
/// like every other key in the app.
///
/// SESSION SCOPE
/// The slot is NOT one of the keypair slots [SecureStorageService.clearSession]
/// keeps, so logout wipes it with the session. A sealed row would otherwise
/// stay unwrappable forever, which is precisely what §11's logout wipe closes.
///
/// STABILITY
/// The key is generated ONCE per install and reused — rotating it would
/// orphan every already-sealed row, and there is nowhere to re-wrap them
/// from. [keyId] therefore carries `device:` + the sha256 fingerprint so a
/// raw reader knows which key wrapped a row without touching storage.

/// `key_id` prefix marking a row sealed under the device key rather than a
/// conversation/group key.
const kDeviceKeyIdPrefix = 'device:';

/// `decrypt_state` a keyless enqueue writes: the body IS present and
/// decryptable, just under the DEVICE key. Distinct from `key_missing`,
/// which means no key of any kind resolves yet.
const kDeviceSealedState = 'device_sealed';

/// Owner of [kDeviceKeySlot] — resolves, and if needed lazily creates, the
/// device-local outbox key.
class DeviceKeyStore {
  DeviceKeyStore(this._storage) : _readOnly = false;

  /// For a notification's text: opens what is sealed, never makes the key and
  /// never seals. Every table of keys is sealed, so whatever is built on this
  /// one can't save any.
  DeviceKeyStore.readOnly(this._storage) : _readOnly = true;

  final SecureStorageService _storage;
  final bool _readOnly;

  /// True when [resolve] GENERATED the key here (slot missing or malformed):
  /// rows sealed under a previous key are undecryptable.
  bool wasRegenerated = false;

  /// The key being made right now, per storage: several stores exist per app
  /// run (messages, signal, history backup) and must end up with one key.
  static final _making = Expando<Future<List<int>>>();

  /// The device-local key, generating and securely storing it on first use.
  /// Read through [SecureStorageService]'s memory on every call and never
  /// kept here: a copy in one store outlived sign-out and sealed rows that
  /// no other store, and no later run, could open (2026-12-22).
  Future<List<int>> resolve() async {
    final stored = _decode(await _storage.read(key: kDeviceKeySlot));
    if (stored != null) return stored;
    if (_readOnly) throw StateError('no device key');
    return _making[_storage] ??=
        _make().whenComplete(() => _making[_storage] = null);
  }

  static List<int>? _decode(String? stored) {
    if (stored == null || stored.isEmpty) return null;
    try {
      final bytes = base64.decode(stored);
      if (bytes.length == 32) return bytes;
      debugPrint('[P8] Device key slot malformed (len ${bytes.length}) — '
          'regenerating: rows sealed with the old key are unrecoverable');
    } catch (e) {
      debugPrint('[P8] Device key slot undecodable — regenerating: $e');
    }
    return null;
  }

  Future<List<int>> _make() async {
    // Another store may have finished one since this caller's read.
    final stored = _decode(await _storage.read(key: kDeviceKeySlot));
    if (stored != null) return stored;
    // Fresh 256-bit key from the platform CSPRNG. A malformed/replaced slot
    // is treated identically: the new key cannot open old sealed rows, which
    // is the honest outcome — that ciphertext is unrecoverable either way.
    final fresh = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    wasRegenerated = true; // P8 (F2): callers report the orphaned rows.
    await _storage.write(key: kDeviceKeySlot, value: base64.encode(fresh));
    return fresh;
  }

  /// `key_id` for a device-sealed row: `device:<sha256(key) hex>`. Uses the
  /// SAME fingerprint [DecryptPass] writes for a decrypted row, so the two
  /// namespaces stay comparable (one corrupted the rotation rule, §8).
  String keyId(List<int> key) =>
      '$kDeviceKeyIdPrefix${DecryptPass.fingerprintOf(key)}';

  static final _aes = AesGcm.with256bits();

  /// Seals [plain] under the device key: nonce (12) ‖ ciphertext ‖ MAC (16).
  Future<Uint8List> seal(List<int> plain) async {
    if (_readOnly) throw StateError('a read-only store seals nothing');
    final key = await _aes.newSecretKeyFromBytes(await resolve());
    final box = await _aes.encrypt(plain, secretKey: key);
    return Uint8List.fromList([...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  /// Opens a [seal]ed value; null when it doesn't open (for example the key
  /// was regenerated after the slot was lost: content_key_lost).
  Future<List<int>?> open(List<int> sealed) async {
    if (sealed.length < 28) return null;
    try {
      final key = await _aes.newSecretKeyFromBytes(await resolve());
      return await _aes.decrypt(
        SecretBox(sealed.sublist(12, sealed.length - 16),
            nonce: sealed.sublist(0, 12),
            mac: Mac(sealed.sublist(sealed.length - 16))),
        secretKey: key,
      );
    } catch (_) {
      return null;
    }
  }
}
