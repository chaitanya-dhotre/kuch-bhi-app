import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:pocketbase/pocketbase.dart';

import '../../data/local/secure_storage/secure_storage_service.dart';
import '../../services/encryption_service.dart';

// Signal P6 (§10, D-19): everything that reads schemes 0 and 1 lives here:
// the 1:1 chat-key derivation from the old X25519 key, the group-key walk
// and its version slots, and the scheme-1 envelope. Phones write neither
// scheme since the P4 and P5 raises; this module is kept only to read
// pre-switch history, and goes when that history is no longer read.

/// One network walk of a group's `group_keys` rows (restore rev 2 R4): what
/// every caller sharing it needs for its own `requireCurrent` check and merge.
class _GroupKeyWalk {
  _GroupKeyWalk(this.newestVersion, this.newestKey, this.candidates);

  final int? newestVersion;
  final List<int>? newestKey;

  /// Opened keys, newest version first, keyed by base64.
  final Map<String, List<int>> candidates;
}

/// X25519 ECDH + HKDF-SHA256 → 32-byte conversation key.
Future<List<int>> _isoDeriveKey(Map<String, dynamic> args) async {
  final x = X25519();
  final hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final myKeyPair = SimpleKeyPairData(
    (args['priv'] as List).cast<int>(),
    publicKey: SimplePublicKey(
      (args['myPub'] as List).cast<int>(),
      type: KeyPairType.x25519,
    ),
    type: KeyPairType.x25519,
  );
  final theirPub = SimplePublicKey(
    (args['theirPub'] as List).cast<int>(),
    type: KeyPairType.x25519,
  );
  final shared = await x.sharedSecretKey(
    keyPair: myKeyPair,
    remotePublicKey: theirPub,
  );
  final derived = await hkdf.deriveKey(
    secretKey: shared,
    nonce: (args['salt'] as List).cast<int>(),
    info: utf8.encode(args['info'] as String),
  );
  return derived.extractBytes();
}

/// The legacy read path, mixed into [EncryptionService] so its callers and
/// test fakes keep their method names.
mixin LegacyCrypto {
  SecureStorageService get legacyStorage;
  PocketBase get legacyPb;

  /// The old X25519 key pair, or null (restore pending, or deleted after
  /// the legacy deletion date).
  Future<SimpleKeyPairData?> readOldKeyPair();

  Future<EncryptResult> encryptMessage(String plaintext, List<int> keyBytes);
  Future<Map<String, String?>> decryptBatch(
    List<int> keyBytes,
    List<Map<String, String>> items,
  );

  static final _legacyAes = AesGcm.with256bits();

  // ── Conversation key ───────────────────────────────────────────

  /// Derives (or loads from cache) the AES-256 key for a direct conversation
  /// using X25519 ECDH + HKDF. Runs the heavy math off the UI isolate.
  Future<List<int>> getOrDeriveConversationKey(
    String conversationId,
    String theirPublicKeyBase64,
  ) async {
    final cacheKey = '${conversationId}_$theirPublicKeyBase64';
    final cached = await legacyStorage.getContactEncryptionKey(cacheKey);
    if (cached != null && cached.isNotEmpty) {
      return base64.decode(cached);
    }

    final myKeyPair = await readOldKeyPair();
    if (myKeyPair == null) {
      throw const MissingKeyException('no device key pair (restore pending)');
    }
    final myPub = await myKeyPair.extractPublicKey();

    debugPrint(
      '[Enc] Deriving key for conv: $conversationId, theirPub: ${theirPublicKeyBase64.substring(0, 10)}...',
    );

    // ECDH + HKDF runs off the UI isolate.
    final keyBytes = await compute(_isoDeriveKey, {
      'priv': await myKeyPair.extractPrivateKeyBytes(),
      'myPub': myPub.bytes,
      'theirPub': base64.decode(theirPublicKeyBase64),
      'salt': utf8.encode(conversationId),
      'info': 'kuchbhi-v1',
    });

    await legacyStorage.saveContactEncryptionKey(cacheKey, base64.encode(keyBytes));
    onKeyArrived?.call();
    return keyBytes;
  }

  /// The 1:1 chat keys for [conversationId]: derived from each accepted old
  /// pin while the old key exists, else read from the vault where an earlier
  /// derivation cached them, plus the ones a restore wrote back from the
  /// history backup (`contact_key_<chat>_r…`). After the legacy deletion date
  /// only the last two are left (P6). A key cached for a pin that isn't
  /// accepted is never used (audit F3).
  Future<List<List<int>>> legacyChatKeys(
    String conversationId,
    Iterable<String> acceptedPubs,
  ) async {
    final keys = <List<int>>[];
    void add(List<int> k) {
      if (k.length == 32 && !keys.any((x) => listEquals(x, k))) keys.add(k);
    }

    if (await readOldKeyPair() != null) {
      for (final pub in acceptedPubs) {
        try {
          add(await getOrDeriveConversationKey(conversationId, pub));
        } catch (e) {
          debugPrint('[Keys] skipped an unusable accepted key: $e');
        }
      }
    }
    final prefix = 'contact_key_${conversationId}_';
    final accepted = acceptedPubs.toSet();
    for (final e in (await legacyStorage.readKeyEntries()).entries) {
      if (!e.key.startsWith(prefix) || e.value.isEmpty) continue;
      final rest = e.key.substring(prefix.length);
      if (!accepted.contains(rest) && !_restoredSlot.hasMatch(rest)) continue;
      try {
        add(base64.decode(e.value));
      } catch (_) {}
    }
    return keys;
  }

  static final _restoredSlot = RegExp(r'^r[0-9a-f]{8}$');

  /// The vault slot a restored 1:1 chat key is written to: the chat and the
  /// key's own fingerprint, because the backup entry carries no public key.
  static String restoredChatKeySlot(String conversationId, String keyB64) {
    final fp = Sha256()
        .toSync()
        .hashSync(utf8.encode(keyB64))
        .bytes
        .take(4)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return 'contact_key_${conversationId}_r$fp';
  }

  /// Fired when a chat key is derived or a group-key version is stored, so
  /// rows waiting with `no_legacy_key` move on (wired to EnvelopeQueue.run).
  void Function()? onKeyArrived;

  static String _envAad(String recordId) => 'kb-env-v1|$recordId';

  /// Scheme-1 envelope: base64(version (4, big-endian; 0 = 1:1 chat key) ‖
  /// nonce (12) ‖ AES-256-GCM(payload)), associated data `kb-env-v1|<id>`.
  Future<String> sealEnvelopeV1(
    List<int> payload,
    List<int> legacyKey,
    int version,
    String recordId,
  ) async {
    final box = await _legacyAes.encrypt(
      payload,
      secretKey: await _legacyAes.newSecretKeyFromBytes(legacyKey),
      aad: utf8.encode(_envAad(recordId)),
    );
    final head = ByteData(4)..setUint32(0, version, Endian.big);
    return base64.encode([
      ...head.buffer.asUint8List(),
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
  }

  /// The group-key version a scheme-1 envelope names, or null when the
  /// envelope is too short or not base64 (`bad_envelope`).
  static int? envelopeV1Version(String envelope) {
    try {
      final b = base64.decode(envelope);
      if (b.length < 4 + 12 + 16) return null;
      return ByteData.sublistView(b, 0, 4).getUint32(0, Endian.big);
    } catch (_) {
      return null;
    }
  }

  /// The payload bytes, or null when [legacyKey] doesn't open it.
  Future<List<int>?> openEnvelopeV1(
    String envelope,
    List<int> legacyKey,
    String recordId,
  ) async {
    try {
      final b = base64.decode(envelope);
      return await _legacyAes.decrypt(
        SecretBox(b.sublist(16, b.length - 16),
            nonce: b.sublist(4, 16), mac: Mac(b.sublist(b.length - 16))),
        secretKey: await _legacyAes.newSecretKeyFromBytes(legacyKey),
        aad: utf8.encode(_envAad(recordId)),
      );
    } catch (_) {
      return null;
    }
  }

  /// The stored version number of a group key (for a scheme-1 envelope's
  /// version field), or null when no versioned slot holds these bytes.
  Future<int?> groupKeyVersionFor(String conversationId, List<int> key) async {
    final encoded = base64.encode(key);
    int? best;
    for (final e in (await _slotsOf(conversationId)).entries) {
      final v = int.tryParse(e.key);
      if (v != null && e.value == encoded && (best == null || v > best)) {
        best = v;
      }
    }
    return best;
  }

  /// The group key stored for [version], or null when this phone lacks it.
  Future<List<int>?> groupKeyForVersion(
      String conversationId, int version) async {
    final v = (await _slotsOf(conversationId))['$version'];
    if (v == null || v.isEmpty) return null;
    try {
      final key = base64.decode(v);
      return key.length == 32 ? key : null;
    } catch (_) {
      return null;
    }
  }

  // ── Group key ─────────────────────────────────────────────────

  /// Returns 32 cryptographically random bytes for use as a group AES key.
  List<int> generateGroupKey() {
    final random = Random.secure();
    return List<int>.generate(32, (_) => random.nextInt(256));
  }

  /// Encrypts [groupKey] for a specific member using X25519 ECDH shared secret.
  /// Returns 'ivBase64:ciphertextBase64'.
  Future<String> encryptGroupKeyForMember(
    List<int> groupKey,
    String memberPublicKeyBase64,
    String conversationId,
  ) async {
    final transportKey = await getOrDeriveConversationKey(
      conversationId + '_gk',
      memberPublicKeyBase64,
    );
    final result = await encryptMessage(base64.encode(groupKey), transportKey);
    return '${result.iv}:${result.ciphertext}';
  }

  /// Returns the current AES group key for [conversationId].
  /// Uses the newest server version when reachable; cached versioned keys are
  /// a transport-failure fallback only.
  Future<List<int>> getOrFetchGroupKey(
    String conversationId,
    String myId,
  ) async {
    try {
      final candidates = await getOrFetchGroupKeyCandidates(
        conversationId,
        myId,
        requireCurrent: true,
      );
      if (candidates.isEmpty) throw Exception('No group key found');
      return candidates.first;
    } catch (e) {
      // NEVER fall back to a zero key — that would produce ciphertext under a
      // publicly-known key. Hard-fail so the caller keeps the message pending.
      debugPrint('[Enc] Failed to fetch group key: $e');
      if (e is MissingKeyException) rethrow;
      throw MissingKeyException(
        'group key unavailable for $conversationId: $e',
      );
    }
  }

  // ── C (2026-10-14): process-lifetime group-key memory ────────────
  //
  // Spec §3 governs keys AT REST. The decrypted body cache already keeps
  // strictly more sensitive plaintext in RAM for the process lifetime, so
  // caching decoded key material here is inside the threat model. ONE
  // readAll() per process replaces the per-conversation platform-channel
  // reads that cost M52 ~30s per warm prefetch and 1–5s per focus return
  // (each decrypt resolve used to re-read secure storage).
  //
  // INVARIANTS:
  // - Every reader goes through _ensureGroupKeyMemLoaded (single-flight).
  // - Every writer is write-through: disk first, then the memory slot.
  //   saveGroupKey awaits the load first so a write can never be swallowed
  //   by an in-flight initial load.
  // - Session-scoped wipes MUST call clearAllGroupKeyCache(): the message
  //   repo session-epoch bump does (logout / account switch — fires on any
  //   auth identity change, including the null transition after signOut's
  //   clearSession wipe), and the in-service key wipes below do.

  /// convId → slot → base64. Slot `''` is the compatibility base slot,
  /// digits are rotation versions. PB record ids contain no underscores,
  /// so the LAST underscore separates conv id from version slot (a suffix
  /// that does not parse as int belongs to the conv id itself).
  Map<String, Map<String, String>> _memGroupKeys = {};
  Future<void>? _memLoad;
  int _memGen = 0;
  bool _memLoaded = false;

  Future<void> _ensureGroupKeyMemLoaded() {
    if (_memLoaded) return Future<void>.value();
    final pending = _memLoad;
    if (pending != null) return pending;
    late final Future<void> self;
    self = _loadGroupKeyMem().whenComplete(() {
      // Failed loads must retry; on success _memLoaded short-circuits.
      // Never clobber a newer load started after clearAllGroupKeyCache.
      if (identical(_memLoad, self)) _memLoad = null;
    });
    _memLoad = self;
    return self;
  }

  Future<void> _loadGroupKeyMem() async {
    final gen = _memGen;
    // The key vault, from storage memory after its first load (K2).
    final all = await legacyStorage.readKeyEntries();
    if (gen != _memGen) return; // cleared mid-load — discard stale snapshot
    final parsed = <String, Map<String, String>>{};
    for (final entry in all.entries) {
      if (!entry.key.startsWith('group_key_')) continue;
      final rest = entry.key.substring('group_key_'.length);
      final i = rest.lastIndexOf('_');
      final suffix = i < 0 ? null : rest.substring(i + 1);
      final versioned = suffix != null && int.tryParse(suffix) != null;
      final conv = versioned ? rest.substring(0, i) : rest;
      final slot = versioned ? (suffix as String) : '';
      (parsed[conv] ??= {})[slot] = entry.value;
    }
    _memGroupKeys = parsed;
    _memLoaded = true;
  }

  /// Write-through into memory. Callers must have awaited
  /// [_ensureGroupKeyMemLoaded] first (every hydrate path does, via
  /// _readLocalCandidates at entry) so the write is visible.
  void _memPut(String conversationId, String slot, String value) {
    (_memGroupKeys[conversationId] ??= {})[slot] = value;
  }

  /// G3: write-through that skips the storage write when memory already
  /// holds [value] (every revalidation used to rewrite every good version).
  Future<void> _putSlotIfChanged(
    String conversationId,
    String slot,
    String value,
  ) async {
    if (_memGroupKeys[conversationId]?[slot] == value) return;
    await legacyStorage.write(
      key: slot.isEmpty
          ? 'group_key_$conversationId'
          : 'group_key_${conversationId}_$slot',
      value: value,
    );
    _memPut(conversationId, slot, value);
    onKeyArrived?.call();
  }

  /// G5: only what the walk reads.
  static const groupKeyFields =
      'key_version,encrypted_key,encrypted_by_user_id,'
      'expand.encrypted_by_user_id.public_key';

  /// Audit F3 (spec C2): the public keys a wrap by [wrapperId] may be opened
  /// with, given the key the server shows for them now. Wired by the
  /// provider to the pin store (pin + history; my own local key for me).
  /// Null = trust the server key (bare test services).
  Future<List<String>> Function(String wrapperId, String serverKey)?
  acceptedWrapperKeys;

  /// G2 test seam: decrypt isolate hops spent by group-key walks.
  @visibleForTesting
  int groupKeyHops = 0;

  /// Network walks started (one `group_keys` request each). The history
  /// sync reads the delta for its per-chat request count (restore rev 2 R5).
  int groupKeyWalks = 0;

  /// R4 (D4): background refreshes skip a group walked this recently.
  static const groupKeyFreshFor = Duration(seconds: 60);

  /// R4 test seam: the clock the freshness window reads.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// R4: the walk running per group; later callers await it (single-flight).
  final Map<String, Future<_GroupKeyWalk>> _groupKeyWalksInFlight = {};
  final Map<String, int> _groupKeyWalkJoins = {};

  /// R4: when each group's last walk opened a key. Cleared with key memory.
  final Map<String, DateTime> _groupKeyWalkedAt = {};

  Future<Map<String, String>> _slotsOf(String conversationId) async {
    await _ensureGroupKeyMemLoaded();
    return _memGroupKeys[conversationId] ?? const <String, String>{};
  }

  /// Fast local-only lookup used by optimistic enqueue. It must never perform
  /// network I/O on the UI path; the durable outbox drain revalidates the
  /// current server key before publishing ciphertext.
  Future<List<int>?> getCachedGroupKey(String conversationId) async {
    final candidates = await _readLocalCandidates(conversationId);
    return candidates.isEmpty ? null : candidates.values.first;
  }

  /// Conversations with a background server revalidation already running —
  /// dedupes the fire-and-forget refresh so one chat open cannot stampede
  /// duplicate `group_keys.getFullList` calls for the same conversation.
  final Set<String> _groupKeyRefreshInFlight = {};

  /// Fired after a successful server-side group-key hydration with `grew`
  /// = the local candidate set gained versions the previous local-first
  /// answer did not have. DecryptPass wires this to re-run rows the stale
  /// key set could not open (rotation-while-closed edge).
  void Function(String conversationId, bool grew)? onGroupKeysRefreshed;

  /// Fire-and-forget server revalidation for the local-first decrypt path.
  /// Failures are swallowed (offline is the normal case); success flows
  /// through the network path below, which fires [onGroupKeysRefreshed].
  void _scheduleGroupKeyRefresh(String conversationId, String myId) {
    // R4 (D4): a walk that succeeded moments ago already holds the answer.
    final walkedAt = _groupKeyWalkedAt[conversationId];
    if (walkedAt != null && now().difference(walkedAt) < groupKeyFreshFor) {
      return;
    }
    if (!_groupKeyRefreshInFlight.add(conversationId)) return;
    unawaited(() async {
      try {
        await getOrFetchGroupKeyCandidates(
          conversationId,
          myId,
          refreshFromServer: true,
        );
      } catch (e) {
        debugPrint(
          '[Enc] background group-key refresh failed for $conversationId: $e',
        );
      } finally {
        _groupKeyRefreshInFlight.remove(conversationId);
      }
    }());
  }

  /// Local candidates for [conversationId] — base compatibility slot +
  /// versioned rotation slots (deduped by bytes, malformed slots ignored).
  /// No network. C (2026-10-14): served entirely from the process-lifetime
  /// memory map — zero platform-channel touches after the first load.
  Future<Map<String, List<int>>> _readLocalCandidates(
    String conversationId,
  ) async {
    final slots = await _slotsOf(conversationId);
    final cachedCandidates = <String, List<int>>{};
    final base = slots[''];
    if (base != null && base.isNotEmpty) {
      try {
        final key = base64.decode(base);
        if (key.length == 32) cachedCandidates[base] = key;
      } catch (_) {}
    }
    // Versioned slots survive rotation and allow offline recovery even when
    // the single compatibility slot was evicted. Newest version first.
    final versioned = slots.entries.where((e) => e.key.isNotEmpty).toList()
      ..sort((a, b) {
        final av = int.tryParse(a.key) ?? -1;
        final bv = int.tryParse(b.key) ?? -1;
        return bv.compareTo(av);
      });
    for (final entry in versioned) {
      try {
        final key = base64.decode(entry.value);
        if (key.length == 32) {
          cachedCandidates.putIfAbsent(entry.value, () => key);
        }
      } catch (_) {}
    }
    return cachedCandidates;
  }

  /// True when at least one key for [conversationId] is already resident in
  /// secure storage — pure local read, no network. The app-start prefetch
  /// (MessageRepositoryImpl.prefetchGroupKeys) uses this to touch only COLD
  /// conversations; warm ones cost one storage scan and zero requests.
  Future<bool> hasLocalGroupKey(String conversationId) async {
    return (await _readLocalCandidates(conversationId)).isNotEmpty;
  }

  /// Finds warm group-key caches for [conversationIds]. C (2026-10-14):
  /// pure memory-map lookup after the one-time process load — the startup
  /// prefetch no longer scans secure storage at all.
  Future<Set<String>> getLocalGroupKeyConversationIds(
    Iterable<String> conversationIds,
  ) async {
    final ids = conversationIds.toSet();
    if (ids.isEmpty) return const <String>{};

    await _ensureGroupKeyMemLoaded();
    final warm = <String>{};
    for (final conversationId in ids) {
      final slots = _memGroupKeys[conversationId];
      if (slots == null) continue;
      for (final value in slots.values) {
        try {
          if (base64.decode(value).length == 32) {
            warm.add(conversationId);
            break;
          }
        } catch (_) {
          // Ignore malformed slots; another retained version may be valid.
        }
      }
    }
    return warm;
  }

  /// Returns every group-key version currently available to this member.
  ///
  /// A conversation has one active cache slot for backwards compatibility,
  /// but historical messages may require an older key after rotation.  The
  /// server's descending version order is authoritative when online; the
  /// cached key is only an offline fallback. Older rows are retained.
  ///
  /// **Display-path latency contract** (loading-issue fix, 2026-10-13): when
  /// the caller does NOT require the current server key (`requireCurrent:
  /// false` — every decrypt/repair/read path) and a local candidate exists,
  /// this returns the local set IMMEDIATELY and revalidates from the server
  /// in the background (deduped per conversation via
  /// [_scheduleGroupKeyRefresh]). Blocking the UI decrypt on a
  /// `group_keys.getFullList` round-trip measured 1–5s per chat open even
  /// though every key was cached. Send paths pass `requireCurrent: true`
  /// and keep the old network-first behavior (freshness is load-bearing
  /// there — see [getOrFetchGroupKey]).
  Future<List<List<int>>> getOrFetchGroupKeyCandidates(
    String conversationId,
    String myId, {
    bool requireCurrent = false,
    bool refreshFromServer = false,
  }) async {
    final cachedCandidates = await _readLocalCandidates(conversationId);

    // LOCAL-FIRST (decrypt/display path): a resident candidate answers the
    // caller now; the server is contacted in the background so rotation
    // freshness still lands (notify → onGroupKeysRefreshed → stuck-row
    // re-run). requireCurrent (send/outbox) and explicit
    // refreshFromServer callers keep the blocking server-authoritative
    // flow below.
    if (!requireCurrent &&
        !refreshFromServer &&
        cachedCandidates.isNotEmpty &&
        myId.isNotEmpty) {
      debugPrint(
        '[Enc] local-first group keys for $conversationId '
        '(${cachedCandidates.length}) — network deferred to background',
      );
      _scheduleGroupKeyRefresh(conversationId, myId);
      return cachedCandidates.values.toList();
    }

    // Bare/offline callers may not have a resolved account id yet. Do not
    // turn a valid local key into a network request with user_id=""; the
    // normal authenticated path always supplies [myId] and can hydrate the
    // retained history below.
    if (myId.isEmpty && cachedCandidates.isNotEmpty) {
      return cachedCandidates.values.toList();
    }

    try {
      // G4: every version would fail without the device key pair (restore
      // pending), so do not spend a request and per-row reads on it. Only
      // with no cache: a cache keeps today's offline fallback below.
      if (cachedCandidates.isEmpty && await readOldKeyPair() == null) {
        throw const MissingKeyException('no device key pair (restore pending)');
      }
      // R4: shared request, unwrap and slot writes; the checks below are
      // this caller's own (send keeps requireCurrent, G-B3).
      final walk = await _sharedGroupKeyWalk(conversationId, myId);
      final newestVersion = walk.newestVersion;
      if (requireCurrent && newestVersion != null && walk.newestKey == null) {
        throw MissingKeyException(
          'current group key version $newestVersion is unavailable',
        );
      }
      final serverCandidates = walk.candidates;
      if (serverCandidates.isNotEmpty) {
        final merged = <String, List<int>>{};
        merged.addAll(serverCandidates);
        for (final entry in cachedCandidates.entries) {
          merged.putIfAbsent(entry.key, () => entry.value);
        }
        // A hydration that landed MORE versions than the local-first answer
        // held (or than we held at entry) must wake the decrypt layer: rows
        // the stale set could not open are re-run (DecryptPass wires the
        // handler and owns the stuck-row retry).
        final grew = merged.length > cachedCandidates.length;
        onGroupKeysRefreshed?.call(conversationId, grew);
        return merged.values.toList();
      }
      // A successful empty/undecryptable server response is not an offline
      // condition. Do not silently send under a stale cached key.
      throw NoGroupKeyException('no decryptable group key for $conversationId');
    } catch (e) {
      if (e is MissingKeyException) rethrow;
      if (cachedCandidates.isEmpty) rethrow;
      debugPrint('[Enc] Group-key history fetch failed; using cache: $e');
    }

    if (cachedCandidates.isEmpty) {
      throw MissingKeyException('group key unavailable for $conversationId');
    }
    return cachedCandidates.values.toList();
  }

  /// R4: one network walk per group at a time; a caller arriving mid-walk
  /// awaits the same one.
  Future<_GroupKeyWalk> _sharedGroupKeyWalk(String conversationId, String myId) {
    final running = _groupKeyWalksInFlight[conversationId];
    if (running != null) {
      _groupKeyWalkJoins[conversationId] =
          (_groupKeyWalkJoins[conversationId] ?? 0) + 1;
      return running;
    }
    _groupKeyWalkJoins[conversationId] = 0;
    final walk = _walkGroupKeys(conversationId, myId)
        // Block body: returning the removed Future would make the walk wait
        // on itself.
        .whenComplete(() {
          _groupKeyWalksInFlight.remove(conversationId);
        });
    return _groupKeyWalksInFlight[conversationId] = walk;
  }

  Future<_GroupKeyWalk> _walkGroupKeys(
    String conversationId,
    String myId,
  ) async {
    groupKeyWalks++;
    final watch = Stopwatch()..start();
    // Do not cap this at 200. A long-lived group can have more rotations
    // than one page; truncation silently loses oldest decrypt keys.
    final list = await legacyPb
        .collection('group_keys')
        .getFullList(
          filter: 'conversation_id="$conversationId"&&user_id="$myId"',
          sort: '-key_version',
          expand: 'encrypted_by_user_id',
          fields: groupKeyFields,
        );
    // G2: one transport key and one isolate hop per wrapper public key.
    // Item ids are list indexes (`fields` leaves the record id out).
    // F3 C2: grouped by wrapper id, then opened only with keys this phone
    // accepted for that wrapper, never the server's word alone.
    final byWrapper = <String, List<Map<String, String>>>{};
    final serverKeyOf = <String, String>{};
    for (var i = 0; i < list.length; i++) {
      final record = list[i];
      final admin = record.expand['encrypted_by_user_id']?.firstOrNull;
      final adminPubKey = admin?.getStringValue('public_key') ?? '';
      final wrapperId = record.getStringValue('encrypted_by_user_id');
      final group = wrapperId.isEmpty ? adminPubKey : wrapperId;
      if (group.isEmpty) continue;
      final parts = record.getStringValue('encrypted_key').split(':');
      if (parts.length != 2) continue;
      serverKeyOf[group] = adminPubKey;
      (byWrapper[group] ??= []).add(
        {'id': '$i', 'iv': parts[0], 'ciphertext': parts[1]},
      );
    }
    final opened = <String, String?>{};
    var hops = 0;
    for (final entry in byWrapper.entries) {
      final serverKey = serverKeyOf[entry.key] ?? '';
      final resolve = acceptedWrapperKeys;
      // A row with no wrapper id can't be checked against a pin: with the
      // check wired it is skipped, not trusted.
      final keys = resolve == null
          ? [serverKey]
          : (entry.key == serverKey
                ? const <String>[]
                : await resolve(entry.key, serverKey));
      var items = entry.value;
      for (final pub in keys) {
        if (pub.isEmpty || items.isEmpty) continue;
        try {
          final transportKey = await getOrDeriveConversationKey(
            '${conversationId}_gk',
            pub,
          );
          hops++;
          groupKeyHops++;
          final got = await decryptBatch(transportKey, items);
          got.forEach((id, plain) {
            if (plain != null) opened[id] = plain;
          });
          // Try the next accepted key only on what is still closed.
          items = [
            for (final it in items)
              if (opened[it['id']] == null) it,
          ];
        } catch (e) {
          debugPrint('[Enc] Skipping undecryptable group key wrapper: $e');
        }
      }
    }
    final serverCandidates = <String, List<int>>{};
    final newestVersion = list.isEmpty
        ? null
        : list.first.getIntValue('key_version');
    List<int>? newestKey;
    var cachedCurrent = false;
    var openedCount = 0;
    // Server order (newest version first), as before G2.
    for (var i = 0; i < list.length; i++) {
      final plain = opened['$i'];
      if (plain == null) continue;
      final List<int> key;
      try {
        key = base64.decode(plain);
      } catch (_) {
        continue;
      }
      if (key.length != 32) continue;
      openedCount++;
      final encoded = base64.encode(key);
      serverCandidates.putIfAbsent(encoded, () => key);
      final version = list[i].getIntValue('key_version');
      if (version == newestVersion && newestKey == null) {
        newestKey = key;
      }
      await _putSlotIfChanged(conversationId, '$version', encoded);
      if (!cachedCurrent) {
        await _putSlotIfChanged(conversationId, '', encoded);
        cachedCurrent = true;
      }
    }
    if (serverCandidates.isNotEmpty) {
      // The server list is sorted by key_version descending.
      final newestEncoded = base64.encode(serverCandidates.values.first);
      await _putSlotIfChanged(conversationId, '', newestEncoded);
      _groupKeyWalkedAt[conversationId] = now();
    }
    debugPrint(
      '[Enc] group keys versions=${list.length} opened=$openedCount '
      'hops=$hops joined=${_groupKeyWalkJoins[conversationId] ?? 0} '
      'ms=${watch.elapsedMilliseconds}',
    );
    return _GroupKeyWalk(newestVersion, newestKey, serverCandidates);
  }

  // ── Public group-key slot writers (C write-through API) ────────
  //
  // External writers must go through these instead of raw storage.write /
  // storage.delete — otherwise the process-lifetime memory map serves stale
  // keys for the rest of the session. Known writers: create-group screen,
  // _rotateGroupKey (message repo), leaveGroup, removal verdict, and the
  // base-slot self-heal.

  /// Write-through save of one group-key slot (base when [version] is null,
  /// a rotation version otherwise). Disk first, then memory.
  Future<void> saveGroupKey(
    String conversationId,
    List<int> key, {
    int? version,
  }) async {
    await _ensureGroupKeyMemLoaded();
    final slot = version?.toString() ?? '';
    final value = base64.encode(key);
    await legacyStorage.write(
      key: slot.isEmpty
          ? 'group_key_$conversationId'
          : 'group_key_${conversationId}_$slot',
      value: value,
    );
    _memPut(conversationId, slot, value);
    onKeyArrived?.call();
  }

  /// Mirror of [SecureStorageService.clearCurrentGroupKey] with memory
  /// write-through: drops the base slot and the NEWEST versioned slot on
  /// both sides, retaining older versions for historical decrypt (leave /
  /// member-removal paths).
  Future<void> clearCurrentGroupKey(String conversationId) async {
    await _ensureGroupKeyMemLoaded();
    final slots = _memGroupKeys[conversationId];
    if (slots == null) return; // nothing on either side
    await legacyStorage.delete(key: 'group_key_$conversationId');
    slots.remove('');
    var newest = -1;
    for (final s in slots.keys) {
      final v = int.tryParse(s);
      if (v != null && v > newest) newest = v;
    }
    if (newest >= 0) {
      await legacyStorage.delete(key: 'group_key_${conversationId}_$newest');
      slots.remove('$newest');
    }
    if (slots.isEmpty) _memGroupKeys.remove(conversationId);
  }

  /// Self-heal hook: the base compatibility slot alone was stale/corrupt —
  /// drop it from disk AND memory; versioned slots stay (the follow-up
  /// refetch re-hydrates a fresh base).
  Future<void> invalidateGroupKeyBase(String conversationId) async {
    await _ensureGroupKeyMemLoaded();
    await legacyStorage.delete(key: 'group_key_$conversationId');
    final slots = _memGroupKeys[conversationId];
    if (slots == null) return;
    slots.remove('');
    if (slots.isEmpty) _memGroupKeys.remove(conversationId);
  }

  /// Session-scoped eviction: forget every cached group key in RAM (disk
  /// untouched). Called from the message-repo session-epoch bump (logout /
  /// account switch) and from the in-service key wipes below. A load
  /// already in flight is discarded via the generation counter.
  void clearAllGroupKeyCache() {
    _groupKeyWalkedAt.clear();
    _memGen++;
    _memLoad = null;
    _memGroupKeys = {};
    _memLoaded = false;
  }
}
