import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../core/decrypt/device_key_store.dart';
import 'app_database.dart';

/// One signed + Kyber prekey pair (libsignal's own record bytes).
class StoredPrekeys {
  const StoredPrekeys({
    required this.signedId,
    required this.kyberId,
    required this.signed,
    required this.kyber,
    required this.createdAt,
    this.retiredAt,
  });

  final int signedId;
  final int kyberId;
  final Uint8List signed;
  final Uint8List kyber;
  final int createdAt;
  final int? retiredAt;
}

/// The libsignal state tables (signal-protocol.md §3, schema 19): sessions,
/// prekeys, seen base keys and sender keys. Raw SQL like [ContentKeyStore];
/// every `sealed` column is sealed with the device key, so a copy of the
/// database alone opens nothing. `sig_seen_base_keys` holds only public keys.
///
/// Writes go through `customStatement`, which runs inside the caller's
/// `db.transaction` when there is one, so the envelope queue saves a session
/// and a content key together. Main isolate only.
class SignalStore {
  SignalStore(this._db, this._device);

  final AppDatabase _db;
  final DeviceKeyStore _device;

  /// The four tables, for the sign-out wipe.
  static const tables = [
    'sig_sessions',
    'sig_prekeys',
    'sig_seen_base_keys',
    'sig_sender_keys',
  ];

  /// Run each in `onCreate` and in the 18 → 19 upgrade.
  static const createSql = [
    'CREATE TABLE IF NOT EXISTS sig_sessions (peer TEXT PRIMARY KEY, '
        'sealed BLOB NOT NULL, updated_at INTEGER NOT NULL)',
    'CREATE TABLE IF NOT EXISTS sig_prekeys (signed_id INTEGER NOT NULL, '
        'kyber_id INTEGER NOT NULL, sealed BLOB NOT NULL, '
        'created_at INTEGER NOT NULL, retired_at INTEGER, '
        'PRIMARY KEY (signed_id, kyber_id))',
    'CREATE TABLE IF NOT EXISTS sig_seen_base_keys (kyber_id INTEGER NOT NULL, '
        'signed_id INTEGER NOT NULL, base_key BLOB NOT NULL, '
        'PRIMARY KEY (kyber_id, signed_id, base_key))',
    'CREATE TABLE IF NOT EXISTS sig_sender_keys (conversation TEXT NOT NULL, '
        'sender TEXT NOT NULL, distribution_id TEXT NOT NULL, '
        'sealed BLOB NOT NULL, created_at INTEGER NOT NULL, '
        'msg_count INTEGER NOT NULL DEFAULT 0, is_own INTEGER NOT NULL DEFAULT 0, '
        'is_current INTEGER NOT NULL DEFAULT 1, '
        'PRIMARY KEY (conversation, sender, distribution_id))',
  ];

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  Future<Uint8List?> _open(QueryRow? r) async {
    if (r == null) return null;
    final open = await _device.open(r.read<Uint8List>('sealed'));
    return open == null ? null : Uint8List.fromList(open);
  }

  // ── Sessions ──

  Future<void> putSession(String peer, List<int> record) async {
    await _db.customStatement(
      'INSERT OR REPLACE INTO sig_sessions (peer, sealed, updated_at) '
      'VALUES (?, ?, ?)',
      [peer, await _device.seal(record), _now()],
    );
  }

  /// The session record, or null when there is none or it no longer opens.
  Future<Uint8List?> getSession(String peer) async => _open(
    await _db
        .customSelect(
          'SELECT sealed FROM sig_sessions WHERE peer = ?',
          variables: [Variable.withString(peer)],
        )
        .getSingleOrNull(),
  );

  /// "Reset secure session", a peer's identity change, a resend request:
  /// the next message to [peer] starts a new PQXDH session.
  Future<void> deleteSession(String peer) => _db.customStatement(
    'DELETE FROM sig_sessions WHERE peer = ?',
    [peer],
  );

  /// Signal P4: sessions, prekeys and seen base keys belong to one identity
  /// key; a new identity (Start fresh, a dropped out-of-date identity)
  /// clears them. Sender keys are left to their own rules (P5).
  Future<void> wipeForNewIdentity() async {
    for (final t in ['sig_sessions', 'sig_prekeys', 'sig_seen_base_keys']) {
      await _db.customStatement('DELETE FROM $t');
    }
  }

  /// Counts for "Copy diagnostics" (no key material).
  Future<Map<String, int>> counts() async => {
    for (final t in tables)
      t: (await _db.customSelect('SELECT count(*) AS n FROM $t').getSingle())
          .read<int>('n'),
  };

  // ── Prekeys ──

  /// §8: the current pair is retired when a new one is published; it still
  /// opens first messages for 7 more days.
  Future<void> retireOtherPrekeys(int signedId, int kyberId, {int? at}) =>
      _db.customStatement(
        'UPDATE sig_prekeys SET retired_at = ? WHERE retired_at IS NULL '
        'AND NOT (signed_id = ? AND kyber_id = ?)',
        [at ?? _now(), signedId, kyberId],
      );

  /// Pairs retired before [cutoffMs] go, with their seen base keys (§8).
  Future<int> deleteRetiredBefore(int cutoffMs) async {
    final old = await _db.customSelect(
      'SELECT signed_id, kyber_id FROM sig_prekeys '
      'WHERE retired_at IS NOT NULL AND retired_at < ?',
      variables: [Variable.withInt(cutoffMs)],
    ).get();
    for (final r in old) {
      final s = r.read<int>('signed_id'), k = r.read<int>('kyber_id');
      await _db.customStatement(
        'DELETE FROM sig_seen_base_keys WHERE signed_id = ? AND kyber_id = ?',
        [s, k],
      );
      await _db.customStatement(
        'DELETE FROM sig_prekeys WHERE signed_id = ? AND kyber_id = ?',
        [s, k],
      );
    }
    return old.length;
  }

  Future<void> putPrekeys(
    int signedId,
    int kyberId,
    List<int> signed,
    List<int> kyber, {
    int? at,
  }) async {
    final sealed = await _device.seal(
      utf8.encode(
        jsonEncode({'s': base64.encode(signed), 'k': base64.encode(kyber)}),
      ),
    );
    await _db.customStatement(
      'INSERT OR REPLACE INTO sig_prekeys (signed_id, kyber_id, sealed, '
      'created_at) VALUES (?, ?, ?, ?)',
      [signedId, kyberId, sealed, at ?? _now()],
    );
  }

  /// Every pair that still opens, newest first (retired ones included: they
  /// still open first messages sent before the retirement).
  Future<List<StoredPrekeys>> allPrekeys() async {
    final rows = await _db
        .customSelect('SELECT * FROM sig_prekeys ORDER BY created_at DESC')
        .get();
    final out = <StoredPrekeys>[];
    for (final r in rows) {
      final open = await _open(r);
      if (open == null) continue;
      final j = jsonDecode(utf8.decode(open)) as Map<String, dynamic>;
      out.add(
        StoredPrekeys(
          signedId: r.read<int>('signed_id'),
          kyberId: r.read<int>('kyber_id'),
          signed: base64.decode(j['s'] as String),
          kyber: base64.decode(j['k'] as String),
          createdAt: r.read<int>('created_at'),
          retiredAt: r.read<int?>('retired_at'),
        ),
      );
    }
    return out;
  }

  // ── Seen base keys (S6) ──

  Future<void> addSeenBaseKey(int kyberId, int signedId, List<int> baseKey) =>
      _db.customStatement(
        'INSERT OR IGNORE INTO sig_seen_base_keys (kyber_id, signed_id, '
        'base_key) VALUES (?, ?, ?)',
        [kyberId, signedId, Uint8List.fromList(baseKey)],
      );

  /// (Kyber id, signed id, base key) for every first message accepted.
  Future<List<(int, int, Uint8List)>> seenBaseKeys() async => [
    for (final r
        in await _db.customSelect('SELECT * FROM sig_seen_base_keys').get())
      (
        r.read<int>('kyber_id'),
        r.read<int>('signed_id'),
        r.read<Uint8List>('base_key'),
      ),
  ];

  // ── Sender keys ──

  Future<void> putSenderKey(
    String conversation,
    String sender,
    String distributionId,
    List<int> record, {
    bool isOwn = false,
    int? at,
  }) async {
    final sealed = await _device.seal(record);
    // An update keeps created_at, msg_count and is_current.
    await _db.customStatement(
      'INSERT INTO sig_sender_keys (conversation, sender, distribution_id, '
      'sealed, created_at, is_own) VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT (conversation, sender, distribution_id) '
      'DO UPDATE SET sealed = excluded.sealed',
      [conversation, sender, distributionId, sealed, at ?? _now(), isOwn ? 1 : 0],
    );
  }

  Future<Uint8List?> getSenderKey(
    String conversation,
    String sender,
    String distributionId,
  ) async => _open(
    await _db
        .customSelect(
          'SELECT sealed FROM sig_sender_keys WHERE conversation = ? '
          'AND sender = ? AND distribution_id = ?',
          variables: [
            Variable.withString(conversation),
            Variable.withString(sender),
            Variable.withString(distributionId),
          ],
        )
        .getSingleOrNull(),
  );
}
