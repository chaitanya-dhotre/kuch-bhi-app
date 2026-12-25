import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Secure-storage slot holding the device sealing key (base64, 32 bytes):
/// the one key that seals every secret Drift column (signal-protocol.md §3,
/// D-2). Lives here, not in `device_key_store.dart`, so the start-up read
/// can name it without an import cycle. Sign-out ([SecureStorageService.clearSession]) wipes it.
const kDeviceKeySlot = 'device_outbox_key';

class SecureStorageService {
  SecureStorageService({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(encryptedSharedPreferences: true),
            );

  final FlutterSecureStorage _storage;

  /// Everything at this moment, in one read. For the background part of a
  /// push, where every further read would cost a quarter of a second, and
  /// which must not change any of it.
  static Future<SecureStorageService> snapshot() async => SecureStorageService(
      storage: _Snapshot(await SecureStorageService().readAll()));

  static const _keyAuthToken       = 'auth_token';
  static const _keyCurrentUserId   = 'current_user_id';
  static const _keyPrivateKey      = 'private_key';
  static const _keyLocalPublicKey  = 'local_public_key';
  static const _keyPbAuthStore     = 'pb_auth_store';
  static const _prefixContactKey   = 'contact_key_';
  /// Signal §3 slots (`id3_identity_<uid>` and the rest of [id3Slots]):
  /// plain entries, not vault entries, so a restore's
  /// clearAllConversationKeys never touches them. Sign-out keeps them (D5);
  /// only account deletion ([deleteIdentitySlots]) removes them.
  static const _prefixId3 = 'id3_';
  static const id3Slots = [
    'id3_identity',
    'id3_reset_pub',
    'id3_backup_pub',
    'id3_restore_owed', // the history backup must be restored after sign-in
  ];

  // ── K1/K2: key memory store + key vault (key-storage-speed spec) ─────
  //
  // Every derived chat key and group-key version lives in ONE vault entry,
  // written to two alternating slots, so a cold start decrypts two entries
  // instead of hundreds. Everything (vault keys, the device key pair, the
  // current user id) is held in memory for the process after one read; the
  // decrypt path never touches the platform channel again. This class is the
  // only writer of those entries, so every wipe below clears memory too.

  static const vaultSlotA = 'key_vault_a';
  static const vaultSlotB = 'key_vault_b';

  /// Entries that live inside the vault, not as their own entry.
  static bool isVaultKey(String key) =>
      key.startsWith(_prefixContactKey) ||
      key.startsWith('group_key_') ||
      key.startsWith('conv_key_');

  static bool _isMemKey(String key) =>
      key == _keyCurrentUserId ||
      key == kDeviceKeySlot ||
      key.startsWith(_prefixId3) ||
      key.startsWith(_keyPrivateKey) ||
      key.startsWith(_keyLocalPublicKey);

  /// Plain entries held in memory (value null = known absent).
  final Map<String, String?> _mem = {};
  int _memEpoch = 0;

  Map<String, String> _vault = {};
  int _vaultGen = 0;
  String? _vaultNewestSlot;
  bool _vaultMigrated = false;
  bool _vaultReady = false;
  Future<void>? _vaultLoad;
  Future<void> _queue = Future<void>.value();
  int _vaultEpoch = 0;

  /// Test seam: vault writes that reached storage.
  @visibleForTesting
  int vaultWrites = 0;

  // ── Auth ──────────────────────────────────────────────────────
  Future<void>    saveAuthToken(String t)   => _storage.write(key: _keyAuthToken, value: t);
  Future<String?> getAuthToken()            => _storage.read(key: _keyAuthToken);
  Future<void>    deleteAuthToken()         => _storage.delete(key: _keyAuthToken);

  Future<void>    saveCurrentUserId(String id) => write(key: _keyCurrentUserId, value: id);
  Future<String?> getCurrentUserId()           => read(key: _keyCurrentUserId);

  Future<void>    savePbAuthStore(String json) => _storage.write(key: _keyPbAuthStore, value: json);
  Future<String?> getPbAuthStore()             => _storage.read(key: _keyPbAuthStore);
  Future<void>    deletePbAuthStore()          => _storage.delete(key: _keyPbAuthStore);

  // ── Encryption keys (per-user scoped slots) ───────────────────
  //
  // Keys are namespaced `private_key_<userId>` / `local_public_key_<userId>`
  // so account switching on one device never collides: logout keeps the
  // keypair under its owner's slot, another account gets its own slot, and
  // the owner returns to a fully intact slot. The pre-scoping GLOBAL slots
  // are only readable via getLegacy* for the one-time adoption in
  // _initEncryptionKeys (and only for the account whose published key
  // matches).

  Future<String?> _scoped(String base) async {
    final uid = await getCurrentUserId();
    if (uid == null || uid.isEmpty) return null;
    return '${base}_$uid';
  }

  Future<void> savePrivateKey(String b64) async {
    final sk = await _scoped(_keyPrivateKey);
    await write(key: sk ?? _keyPrivateKey, value: b64);
  }

  Future<String?> getPrivateKey() async {
    final sk = await _scoped(_keyPrivateKey);
    if (sk == null) return null;
    return read(key: sk);
  }

  Future<void> saveLocalPublicKey(String b64) async {
    final sk = await _scoped(_keyLocalPublicKey);
    await write(key: sk ?? _keyLocalPublicKey, value: b64);
  }

  Future<String?> getLocalPublicKey() async {
    final sk = await _scoped(_keyLocalPublicKey);
    if (sk == null) return null;
    return read(key: sk);
  }

  /// Pre-scoping global slots (migration source only).
  Future<String?> getLegacyPrivateKey() => read(key: _keyPrivateKey);
  Future<String?> getLegacyLocalPublicKey() => read(key: _keyLocalPublicKey);

  Future<void> saveContactEncryptionKey(String contactOrConvId, String keyB64) =>
      write(key: '$_prefixContactKey$contactOrConvId', value: keyB64);

  Future<String?> getContactEncryptionKey(String contactOrConvId) =>
      read(key: '$_prefixContactKey$contactOrConvId');

  /// K4: load the user id, key pair and vault into memory now (one storage
  /// call), so the first chat finds them there.
  Future<void> warmKeys() => _ensureVault();

  // ── Generic passthrough (vault and memory aware) ──────────────
  Future<void> write({required String key, required String value}) async {
    if (isVaultKey(key)) {
      await _ensureVault();
      _vault[key] = value;
      // Memory keeps the key even if this write fails: the next vault write
      // carries it, so a failed write never drops a group-key version.
      await _persistVault();
      return;
    }
    await _storage.write(key: key, value: value);
    if (_isMemKey(key)) _mem[key] = value;
  }

  Future<String?> read({required String key}) async {
    if (isVaultKey(key)) {
      await _ensureVault();
      return _vault[key];
    }
    if (!_isMemKey(key)) return _storage.read(key: key);
    final loading = _vaultLoad;
    if (!_mem.containsKey(key) && loading != null) {
      // The load's readAll fills this; a call of our own would queue behind it.
      try {
        await loading;
      } catch (_) {}
    }
    if (_mem.containsKey(key)) return _mem[key];
    final epoch = _memEpoch;
    final value = await _storage.read(key: key);
    // A write or wipe that landed while this read ran wins.
    if (epoch == _memEpoch) _mem.putIfAbsent(key, () => value);
    return value;
  }

  /// Raw entries, without the vault's contents. Key code reads
  /// [readKeyEntries] instead.
  Future<Map<String, String>> readAll() => _storage.readAll();

  /// Every vault entry (derived chat keys and group-key versions), from
  /// memory after the first load.
  Future<Map<String, String>> readKeyEntries() async {
    await _ensureVault();
    return Map.of(_vault);
  }

  Future<void> delete({required String key}) async {
    if (isVaultKey(key)) {
      await _removeVaultKeys((k) => k == key);
      return;
    }
    await _storage.delete(key: key);
    if (_isMemKey(key)) _mem[key] = null;
  }

  // ── Derived key cache invalidation ───────────────────────────
  /// Clears all cached derived conversation keys (contact_key_* entries).
  /// Call when the remote peer's public key has changed (e.g. they reinstalled).
  Future<void> clearAllContactKeys() =>
      _removeVaultKeys((k) => k.startsWith(_prefixContactKey));

  /// Clears all cached derived conversation keys (contact_key_, conv_key_, and group_key_ prefixes).
  Future<void> clearAllConversationKeys() => _removeVaultKeys(isVaultKey);

  /// Removes the active group-key cache while retaining older versioned
  /// entries. Historical group messages remain readable after a member leaves
  /// or is removed, but the just-active key is not left in the local cache.
  Future<void> clearCurrentGroupKey(String conversationId) async {
    await _ensureVault();
    final prefix = 'group_key_${conversationId}_';
    var newestVersion = -1;
    String? newestKey;
    for (final key in _vault.keys) {
      if (!key.startsWith(prefix)) continue;
      final version = int.tryParse(key.substring(prefix.length));
      if (version != null && version > newestVersion) {
        newestVersion = version;
        newestKey = key;
      }
    }
    await _removeVaultKeys(
      (k) => k == 'group_key_$conversationId' || k == newestKey,
    );
  }

  // ── Full wipe ─────────────────────────────────────────────────
  Future<void> clearAll() async {
    await _drainQueue();
    _resetMemory(keepKeyPair: false);
    await _storage.deleteAll();
  }

  /// Sign-out wipe: EVERYTHING except the local keypair. With the Drift DB
  /// wiped there is no ciphertext left for the keypair to open, and keeping
  /// it means the same account re-logging in keeps its decryptability
  /// (history re-syncs readable). A DIFFERENT account logging in is caught
  /// by the pubkey-mismatch guard in _initEncryptionKeys, which drops the
  /// foreign keypair and restores-or-generates for the new account.
  Future<void> clearSession() async {
    await _drainQueue();
    _resetMemory(keepKeyPair: true);
    final all = await _storage.readAll();
    for (final key in all.keys.toList()) {
      // Keep every keypair slot (legacy + per-user scoped variants).
      if (key == _keyPrivateKey ||
          key.startsWith('${_keyPrivateKey}_') ||
          key == _keyLocalPublicKey ||
          key.startsWith('${_keyLocalPublicKey}_') ||
          key.startsWith(_prefixId3)) {
        continue;
      }
      await _storage.delete(key: key);
    }
    // A seal during the deletes above may have read the old key back.
    _memEpoch++;
    _mem.remove(kDeviceKeySlot);
  }

  /// Drops THIS user's stored keypair (account-mismatch guard). Never
  /// touches the legacy global slot — that belongs to whichever account
  /// still has to be migrated.
  ///
  /// [includeGlobalCopy] (signal P6, old key deleted for good): also drops
  /// the pre-scoping global slot when it holds this same key pair.
  Future<void> deleteKeyPair({bool includeGlobalCopy = false}) async {
    final sk1 = await _scoped(_keyPrivateKey);
    final sk2 = await _scoped(_keyLocalPublicKey);
    if (includeGlobalCopy && sk2 != null) {
      final mine = await read(key: sk2);
      if (mine != null && mine == await getLegacyLocalPublicKey()) {
        await delete(key: _keyPrivateKey);
        await delete(key: _keyLocalPublicKey);
      }
    }
    if (sk1 != null) await delete(key: sk1);
    if (sk2 != null) await delete(key: sk2);
  }

  /// Account deletion only: removes this user's `id3_` slots. Not part of
  /// [deleteKeyPair], whose other caller (Restore with recovery key) must
  /// keep the identity key.
  Future<void> deleteIdentitySlots() async {
    for (final base in id3Slots) {
      final k = await _scoped(base);
      if (k != null) await delete(key: k);
    }
  }

  // ── Vault internals ───────────────────────────────────────────

  /// Memory after a wipe: an empty vault with nothing left to migrate (the
  /// wipe deletes the old per-key entries too).
  void _resetMemory({required bool keepKeyPair}) {
    _memEpoch++;
    if (keepKeyPair) {
      _mem.removeWhere((k, _) => !k.startsWith(_keyPrivateKey) &&
          !k.startsWith(_keyLocalPublicKey) &&
          !k.startsWith(_prefixId3));
      _mem[_keyCurrentUserId] = null;
    } else {
      _mem.clear();
    }
    _vaultEpoch++;
    _vault = {};
    _vaultGen = 0;
    _vaultNewestSlot = null;
    _vaultMigrated = true;
    _vaultReady = true;
    _vaultLoad = null;
  }

  Future<void> _drainQueue() => _queue;

  Future<void> _ensureVault() {
    if (_vaultReady) return Future<void>.value();
    final pending = _vaultLoad;
    if (pending != null) return pending;
    late final Future<void> self;
    self = _loadVault().whenComplete(() {
      // A failed load retries on the next read.
      if (identical(_vaultLoad, self)) _vaultLoad = null;
    });
    _vaultLoad = self;
    return self;
  }

  /// One readAll, not one read per entry: plugin 9.2.4 reopens
  /// EncryptedSharedPreferences on EVERY call (~250 ms on the Redmi S2), so
  /// the call count is the cost. Once migrated only ~10 entries are left.
  /// The same call fills the user id and key pair memory (K1).
  Future<void> _loadVault() async {
    final epoch = _vaultEpoch;
    final memEpoch = _memEpoch;
    final all = await _storage.readAll();
    if (memEpoch == _memEpoch) {
      final uid = all[_keyCurrentUserId];
      for (final k in [
        _keyCurrentUserId,
        kDeviceKeySlot,
        _keyPrivateKey,
        _keyLocalPublicKey,
        if (uid != null && uid.isNotEmpty) ...[
          '${_keyPrivateKey}_$uid',
          '${_keyLocalPublicKey}_$uid',
          for (final base in id3Slots) '${base}_$uid',
        ],
      ]) {
        // A write or wipe that landed while readAll ran wins.
        _mem.putIfAbsent(k, () => all[k]);
      }
    }
    if (epoch != _vaultEpoch) return; // wiped mid-load: the wipe's state wins
    final a = parseVaultSlot(all[vaultSlotA]);
    final b = parseVaultSlot(all[vaultSlotB]);
    final VaultSlot? newest;
    if (a == null) {
      newest = b;
    } else if (b == null) {
      newest = a;
    } else {
      newest = b.gen > a.gen ? b : a;
    }
    _vault = Map.of(newest?.keys ?? const {});
    _vaultGen = newest?.gen ?? 0;
    _vaultNewestSlot =
        newest == null ? null : (identical(newest, a) ? vaultSlotA : vaultSlotB);
    _vaultMigrated = newest?.migrated ?? false;
    if (!_vaultMigrated) _mergeLegacyEntries(all);
    _vaultReady = true;
    if (!_vaultMigrated) unawaited(_finishMigration(epoch));
  }

  /// K3 step 1: the old per-key entries from the load's readAll, merged into
  /// memory. The vault wins over an old entry (a retry after a failed delete
  /// can find both).
  final Set<String> _legacyKeys = {};

  void _mergeLegacyEntries(Map<String, String> all) {
    _legacyKeys.clear();
    for (final e in all.entries) {
      if (!isVaultKey(e.key)) continue;
      _legacyKeys.add(e.key);
      _vault.putIfAbsent(e.key, () => e.value);
    }
  }

  /// K3 steps 2–4: write the vault, read it back and check it, and only then
  /// delete the old entries. Any failure keeps them; the next start retries.
  Future<void> _finishMigration(int epoch) async {
    try {
      final written = await _persistVault();
      if (epoch != _vaultEpoch) return;
      final back = parseVaultSlot(await _storage.read(key: written.slot));
      if (back == null || !mapEquals(back.keys, written.keys)) {
        throw StateError('vault read-back did not match');
      }
      for (final key in _legacyKeys) {
        // Checked: every key read from the old entries is in the vault, unless
        // it was deleted since (a delete also removes its old entry).
        if (_vault.containsKey(key) && !written.keys.containsKey(key)) {
          throw StateError('vault is missing $key');
        }
      }
      for (final key in _legacyKeys.toList()) {
        if (epoch != _vaultEpoch) return;
        await _storage.delete(key: key);
        _legacyKeys.remove(key);
      }
      if (epoch != _vaultEpoch) return;
      _vaultMigrated = true;
      await _persistVault();
      debugPrint('[Keys] vault migration done');
    } catch (e) {
      debugPrint('[Keys] vault migration failed, old entries kept: $e');
    }
  }

  Future<void> _removeVaultKeys(bool Function(String key) test) async {
    await _ensureVault();
    final before = _vault.length;
    _vault.removeWhere((k, _) => test(k));
    final removed = _vault.length != before;
    if (!_vaultMigrated) {
      // An old entry left behind would be merged back in on the next start.
      final stale = [
        for (final k in (await _storage.readAll()).keys)
          if (isVaultKey(k) && test(k)) k,
      ];
      for (final k in stale) {
        await _storage.delete(key: k);
        _legacyKeys.remove(k);
      }
    }
    if (removed) await _persistVault();
  }

  /// One vault write at a time. Each write saves memory as it is when the
  /// write runs, into the slot that does not hold the newest copy, so a
  /// write that dies halfway leaves the other slot whole.
  Future<({String slot, Map<String, String> keys})> _persistVault() {
    final epoch = _vaultEpoch;
    final run = _queue.then((_) async {
      if (epoch != _vaultEpoch) {
        // Wiped while queued: the wipe already deleted both slots.
        return (slot: _vaultNewestSlot ?? vaultSlotA, keys: Map.of(_vault));
      }
      final snapshot = Map.of(_vault);
      final gen = _vaultGen + 1;
      final slot = _vaultNewestSlot == vaultSlotA ? vaultSlotB : vaultSlotA;
      await _storage.write(
        key: slot,
        value: encodeVaultSlot(
          VaultSlot(gen: gen, migrated: _vaultMigrated, keys: snapshot),
        ),
      );
      vaultWrites++;
      if (epoch == _vaultEpoch) {
        _vaultGen = gen;
        _vaultNewestSlot = slot;
      }
      return (slot: slot, keys: snapshot);
    });
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }
}

class _Snapshot extends FlutterSecureStorage {
  const _Snapshot(this._all);
  final Map<String, String> _all;

  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      _all[key];

  @override
  Future<Map<String, String>> readAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      _all;

  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) =>
      throw UnsupportedError('a snapshot is read-only');

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) =>
      throw UnsupportedError('a snapshot is read-only');

  @override
  Future<void> deleteAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) =>
      throw UnsupportedError('a snapshot is read-only');
}

/// One vault slot on disk.
class VaultSlot {
  const VaultSlot({required this.gen, required this.migrated, required this.keys});
  final int gen;
  final bool migrated;
  final Map<String, String> keys;
}

String encodeVaultSlot(VaultSlot s) =>
    jsonEncode({'v': 1, 'gen': s.gen, 'm': s.migrated, 'keys': s.keys});

/// Null when [raw] is missing or does not parse (a torn or corrupt write).
VaultSlot? parseVaultSlot(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  try {
    final json = jsonDecode(raw) as Map<String, dynamic>;
    if (json['v'] != 1) return null;
    return VaultSlot(
      gen: json['gen'] as int,
      migrated: json['m'] as bool,
      keys: (json['keys'] as Map<String, dynamic>).cast<String, String>().map(
            (k, v) => MapEntry(k, v),
          ),
    );
  } catch (_) {
    return null;
  }
}

final secureStorageProvider = Provider<SecureStorageService>(
  (_) => SecureStorageService(),
);
