import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';

import 'app_database.dart';
import 'tables/app_settings_table.dart';

/// One contact's pinned key (key-change-warning spec §4 A1). `key` is the
/// accepted X25519 public key; `pendingKey` is a different key the server
/// showed later and the user has not accepted yet.
class ContactKey {
  const ContactKey({
    required this.userId,
    required this.key,
    this.previousKeys = const [],
    this.pendingKey,
    this.pendingSince,
    this.verified = false,
    this.notifiedKey,
    this.identityKey,
    this.resetKey,
    this.idState,
    this.idChangedAt,
  });

  final String userId;
  final String key;

  /// Earlier accepted keys, newest first. Old messages still open with them.
  final List<String> previousKeys;
  final String? pendingKey;
  final DateTime? pendingSince;
  final bool verified;

  /// The pending key the "security code changed" lines were written for.
  final String? notifiedKey;

  /// Signal P4 (schema 21): the pinned libsignal identity key and reset key
  /// (base64), null while this is still an old pin (§8).
  final String? identityKey;
  final String? resetKey;

  /// `pinned`, `unconfirmed` (after a forced change) or `quiet` (a publish
  /// whose proof failed: the pin stays). Null for an old pin.
  final String? idState;

  /// The `<time>` (unix seconds) of the publish this pin came from.
  final int? idChangedAt;

  bool get hasIdentity => identityKey != null && identityKey!.isNotEmpty;

  bool get isPending => pendingKey != null;

  /// Every key this phone has accepted for the contact, current first.
  List<String> get acceptedKeys => [key, ...previousKeys];
}

/// Settings key (spec E1): the server key for ME that differs from this
/// phone's, set at sign-in, cleared when the user keeps or restores.
const kOwnKeyMismatchSetting = 'own_key_mismatch';

/// Local "security code changed" lines (spec A4, D6) carry the contact in
/// their id: `sys_kc_<userId>_<uuid>`. PocketBase ids have no underscore.
const kKeyChangeLinePrefix = 'sys_kc_';

String keyChangeLineId(String userId, String unique) =>
    '$kKeyChangeLinePrefix${userId}_$unique';

/// The contact a key-change line is about, or null for any other row.
String? keyChangeLineUserId(String localId) {
  if (!localId.startsWith(kKeyChangeLinePrefix)) return null;
  final rest = localId.substring(kKeyChangeLinePrefix.length);
  final cut = rest.indexOf('_');
  return cut <= 0 ? null : rest.substring(0, cut);
}

String keyChangeLineText(String? name) {
  final who = (name == null || name.trim().isEmpty) ? 'A contact' : name.trim();
  return "$who's security code changed. Tap to check it.";
}

/// Signal P4 lines (§8 table): the kind rides in the line's id
/// (`sys_kc_<user>_<kind>-<uuid>`), so the text is rebuilt after a restart.
abstract final class IdLine {
  static const switched = 'sw';
  static const reset = 'rs';
  static const forced = 'fc';
  static const quiet = 'qt';
}

String keyChangeLineTextFor(String localId, String? name) {
  final known = name != null && name.trim().isNotEmpty;
  final who = known ? name.trim() : 'A contact';
  final them = known ? who : 'them';
  final rest = localId.startsWith(kKeyChangeLinePrefix)
      ? localId.substring(kKeyChangeLinePrefix.length)
      : '';
  final cut = rest.indexOf('_');
  final kind = cut < 0 ? '' : rest.substring(cut + 1).split('-').first;
  return switch (kind) {
    IdLine.switched =>
      '$who updated to stronger security. Nothing for you to do.',
    IdLine.reset =>
      '$who reinstalled Kuch Bhi or changed phones, and confirmed it with '
          'their recovery key',
    IdLine.forced =>
      "$who's security code changed, and nothing proves it was $them. Check "
          'the code together in person or on a video call before you chat.',
    IdLine.quiet =>
      "$who's security code changed, but this phone couldn't confirm it yet. "
          'Tap to check it with $them.',
    _ => keyChangeLineText(name),
  };
}

/// One key_bundles row as a friend's phone sees it (§8).
class PublishedIdentity {
  const PublishedIdentity({
    required this.userId,
    required this.kind,
    required this.proofMsg,
    required this.proof,
    required this.identityKey,
    required this.resetKey,
    this.legacyPub = '',
  });

  final String userId;
  final String kind;
  final String proofMsg;
  final String proof;
  final String identityKey;
  final String resetKey;
  final String legacyPub;

  List<String> get _parts => proofMsg.split('|');

  /// The signed string's fields, or null when it doesn't match this row.
  ({String prev, int time})? get parsed {
    final p = _parts;
    if (p.length != 8 || p[0] != 'kuchbhi-id-v1' || p[1] != kind) return null;
    if (p[2] != userId || p[4] != identityKey || p[5] != resetKey) return null;
    final t = int.tryParse(p[7]);
    return t == null ? null : (prev: p[3], time: t);
  }
}

/// What [ContactKeyStore.observeIdentity] did (§8 "What a friend's phone
/// does when a key changes").
enum IdentityChange { none, first, switched, reset, changed, forced, quiet }

/// The signature checks the §8 table needs (KbCrypto in the app).
abstract interface class ProofChecker {
  /// XEdDSA by a libsignal identity key (33 bytes) or a raw old key (32).
  bool xeddsa(List<int> publicKey, String message, List<int> signature);

  /// Ed25519 by a reset key (32 bytes).
  bool ed25519(List<int> publicKey, String message, List<int> signature);
}

/// `id_state` values (schema 21).
abstract final class IdState {
  static const pinned = 'pinned';
  static const unconfirmed = 'unconfirmed';
  static const quiet = 'quiet';
}

/// What [ContactKeyStore.observe] did with a server key.
enum KeyObservation { ignored, firstSeen, same, cleared, stillPending, changed }

/// Trust-on-first-use pins per contact (audit F3). A raw-SQL table, not a
/// generated drift table: drift_dev cannot run on this toolchain (see the
/// requests and media-send work logs). Encryption reads only the pin, never
/// the server's `users.public_key`.
class ContactKeyStore {
  ContactKeyStore(this._db);

  final AppDatabase _db;

  static const createSql =
      'CREATE TABLE IF NOT EXISTS contact_keys ('
      'user_id TEXT NOT NULL PRIMARY KEY, '
      'key TEXT NOT NULL, '
      "previous_keys TEXT NOT NULL DEFAULT '[]', "
      'pending_key TEXT, '
      'pending_since INTEGER, '
      'verified INTEGER NOT NULL DEFAULT 0, '
      'notified_key TEXT, '
      'updated_at INTEGER NOT NULL, '
      'identity_key TEXT, '
      'reset_key TEXT, '
      'id_state TEXT, '
      'id_changed_at INTEGER)';

  /// Schema 20 → 21 (signal P4): nullable, no default, no row touched. A
  /// NULL identity key means "still an old pin".
  static const identityColumns = [
    ('identity_key', 'TEXT'),
    ('reset_key', 'TEXT'),
    ('id_state', 'TEXT'),
    ('id_changed_at', 'INTEGER'),
  ];

  static Future<void> addIdentityColumns(AppDatabase db) async {
    final ddl = await db
        .customSelect(
          "SELECT sql FROM sqlite_master WHERE type='table' "
          "AND name='contact_keys'",
        )
        .getSingleOrNull();
    if (ddl == null) {
      await db.customStatement(createSql);
      return;
    }
    final sql = ddl.read<String>('sql');
    for (final (col, type) in identityColumns) {
      if (!sql.contains(col)) {
        await db.customStatement(
          'ALTER TABLE contact_keys ADD COLUMN $col $type',
        );
      }
    }
  }

  /// Migration 14 → 15 (spec F1): one pin per cached key, me excluded,
  /// unverified, silent. Guarded for the minimal migration fixtures.
  static Future<void> seedFromUsers(AppDatabase db) async {
    final hasUsers = await db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='users_table'",
        )
        .getSingleOrNull();
    if (hasUsers == null) return;
    final hasSettings = await db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type='table' "
          "AND name='app_settings_table'",
        )
        .getSingleOrNull();
    final notMe = hasSettings == null
        ? ''
        : ' AND id NOT IN (SELECT value FROM app_settings_table '
              "WHERE key = '${AppSettingsKeys.currentUserId}')";
    await db.customStatement(
      'INSERT OR IGNORE INTO contact_keys (user_id, key, updated_at) '
      'SELECT id, public_key, ${DateTime.now().millisecondsSinceEpoch} '
      "FROM users_table WHERE public_key IS NOT NULL AND public_key != ''"
      '$notMe',
    );
  }

  final _changes = StreamController<String>.broadcast();

  /// User ids whose pin row changed in this process.
  Stream<String> get changes => _changes.stream;

  /// Pins a restore wrote straight into the table: open screens read again.
  void announce(Iterable<String> userIds) => userIds.forEach(_changes.add);

  Stream<ContactKey?> watch(String userId) async* {
    yield await get(userId);
    yield* changes.where((id) => id == userId).asyncMap((_) => get(userId));
  }

  Future<ContactKey?> get(String userId) async {
    final row = await _db
        .customSelect(
          'SELECT * FROM contact_keys WHERE user_id = ?',
          variables: [Variable.withString(userId)],
        )
        .getSingleOrNull();
    return row == null ? null : _fromRow(row);
  }

  /// Contacts with a key waiting for the user, oldest change first.
  Future<List<ContactKey>> pending() async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM contact_keys WHERE pending_key IS NOT NULL '
          'ORDER BY pending_since',
        )
        .get();
    return rows.map(_fromRow).toList();
  }

  Future<String?> _me() =>
      _db.settingsDao.getSetting(AppSettingsKeys.currentUserId);

  /// Spec A2: the one entry point every server key passes through.
  Future<KeyObservation> observe(String userId, String? serverKey) async {
    if (serverKey == null || serverKey.isEmpty || userId.isEmpty) {
      return KeyObservation.ignored;
    }
    if (userId == await _me()) return KeyObservation.ignored;
    final now = DateTime.now().millisecondsSinceEpoch;
    final row = await get(userId);
    if (row == null) {
      await _db.customStatement(
        'INSERT OR IGNORE INTO contact_keys (user_id, key, updated_at) '
        'VALUES (?, ?, ?)',
        [userId, serverKey, now],
      );
      _changes.add(userId);
      return KeyObservation.firstSeen;
    }
    if (row.key.isEmpty) {
      // A row made by an identity pin before any old key was seen (§8 first).
      await _db.customStatement(
        'UPDATE contact_keys SET key = ?, updated_at = ? WHERE user_id = ?',
        [serverKey, now, userId],
      );
      _changes.add(userId);
      return KeyObservation.firstSeen;
    }
    if (serverKey == row.key) {
      if (!row.isPending) return KeyObservation.same;
      // D-14: back to the pin, pending clears silently.
      await _db.customStatement(
        'UPDATE contact_keys SET pending_key = NULL, pending_since = NULL, '
        'notified_key = NULL, updated_at = ? WHERE user_id = ?',
        [now, userId],
      );
      _changes.add(userId);
      return KeyObservation.cleared;
    }
    if (serverKey == row.pendingKey) return KeyObservation.stillPending;
    // A key from `previous_keys` is still a change (spec A2).
    await _db.customStatement(
      'UPDATE contact_keys SET pending_key = ?, pending_since = ?, '
      'updated_at = ? WHERE user_id = ?',
      [serverKey, now, now, userId],
    );
    _changes.add(userId);
    return KeyObservation.changed;
  }

  /// Spec C2: keys a group-key wrap by [wrapperId] may be opened with. Me →
  /// my own local key only; anyone else → their accepted keys after the
  /// server key passed [observe] (a pending key is never among them).
  Future<List<String>> keysForWrapper(
    String wrapperId,
    String serverKey, {
    required Future<String?> Function() myLocalKey,
  }) async {
    if (wrapperId == await _me()) {
      final local = await myLocalKey();
      return [if (local != null && local.isNotEmpty) local];
    }
    await observe(wrapperId, serverKey);
    return (await get(wrapperId))?.acceptedKeys ?? const [];
  }

  /// Spec A5: the pending key becomes the pin; the old one moves to history.
  /// Returns false when nothing was pending.
  Future<bool> accept(String userId, {bool verified = false}) async {
    final row = await get(userId);
    final pending = row?.pendingKey;
    if (row == null || pending == null) return false;
    final previous = [row.key, ...row.previousKeys.where((k) => k != pending)];
    await _db.customStatement(
      'UPDATE contact_keys SET key = ?, previous_keys = ?, pending_key = NULL, '
      'pending_since = NULL, notified_key = NULL, verified = ?, updated_at = ? '
      'WHERE user_id = ?',
      [
        pending,
        jsonEncode(previous),
        verified ? 1 : 0,
        DateTime.now().millisecondsSinceEpoch,
        userId,
      ],
    );
    _changes.add(userId);
    return true;
  }

  Future<void> setVerified(String userId, bool verified) async {
    await _db.customStatement(
      'UPDATE contact_keys SET verified = ?, updated_at = ? WHERE user_id = ?',
      [verified ? 1 : 0, DateTime.now().millisecondsSinceEpoch, userId],
    );
    _changes.add(userId);
  }

  /// Records that the lines for [pendingKey] were written (spec A4).
  Future<void> markNotified(String userId, String pendingKey) async {
    await _db.customStatement(
      'UPDATE contact_keys SET notified_key = ? WHERE user_id = ? '
      'AND pending_key = ?',
      [pendingKey, userId, pendingKey],
    );
  }

  // ── Signal P4: identity pins (§8) ──

  /// The pinned identity, or null while [userId] has only an old pin.
  Future<ContactKey?> pinnedIdentity(String userId) async {
    final row = await get(userId);
    return row != null && row.hasIdentity ? row : null;
  }

  /// §8: a forced change blocks sends until the code is verified in person.
  Future<bool> isSendBlocked(String userId) async =>
      (await get(userId))?.idState == IdState.unconfirmed;

  /// Applies the §8 table to one published row. [serverOldKey] fills a new
  /// pin row's old key (`users.public_key`), so [observe] sees no change.
  /// The caller writes the chat line for [IdentityChange.switched],
  /// `reset`, `forced` and `quiet`, and drops the session when the identity
  /// key changed.
  ///
  /// With no identity key pinned and no code ever compared, a `reset` or
  /// `change` is a first meeting: pinned on the server's word like a `first`,
  /// not verified. The server took it only with the friend's last recovery
  /// key; a server that lies could send a `first` as well.
  ///
  /// While [backupStillBrings] the pins, what can't be checked for want of one
  /// is not judged: nothing is written, and the row is looked at again later.
  Future<IdentityChange> observeIdentity(
    PublishedIdentity pub,
    ProofChecker check, {
    String? serverOldKey,
    Future<bool> Function()? backupStillBrings,
  }) async {
    if (pub.identityKey.isEmpty || pub.userId.isEmpty) {
      return IdentityChange.none;
    }
    if (pub.userId == await _me()) return IdentityChange.none;
    final pin = await get(pub.userId);
    final pinnedIk = pin?.hasIdentity == true ? pin!.identityKey : null;
    if (pinnedIk == pub.identityKey && pin!.resetKey == pub.resetKey) {
      return IdentityChange.none; // what we have (prekeys may differ)
    }
    final f = pub.parsed;
    final sig = _b64(pub.proof);
    IdentityChange? verdict;
    String state = IdState.pinned;
    bool? verified; // null = keep
    if (f == null || (pin?.idChangedAt != null && f.time <= pin!.idChangedAt!)) {
      verdict = IdentityChange.quiet; // malformed, or an older proof replayed
    } else {
      switch (pub.kind) {
        case 'first':
          final ok = pub.legacyPub.isEmpty &&
              pinnedIk == null &&
              f.prev == '-' &&
              sig != null &&
              check.xeddsa(_b64(pub.identityKey)!, pub.proofMsg, sig);
          verdict = ok ? IdentityChange.first : null;
        case 'switch':
          final old = (pin != null && pin.key.isNotEmpty)
              ? pin.key
              : pub.legacyPub;
          final ok = pinnedIk == null &&
              old.isNotEmpty &&
              f.prev == pub.legacyPub &&
              sig != null &&
              _b64(old) != null &&
              check.xeddsa(_b64(old)!, pub.proofMsg, sig);
          if (ok) {
            verdict = IdentityChange.switched;
            verified = false;
          }
        case 'reset' || 'change' when pinnedIk == null && pin?.verified != true:
          if (await backupStillBrings?.call() ?? false) return IdentityChange.none;
          verdict = IdentityChange.first;
        case 'reset':
        case 'change':
          final rk = pin?.resetKey;
          final ok = pinnedIk != null &&
              rk != null &&
              f.prev == pinnedIk &&
              (pub.kind == 'reset'
                  ? pub.resetKey == rk
                  : pub.identityKey == pinnedIk) &&
              sig != null &&
              check.ed25519(_b64(rk)!, pub.proofMsg, sig);
          if (ok) {
            verdict = pub.kind == 'reset'
                ? IdentityChange.reset
                : IdentityChange.changed;
            // A pin still waiting for an in-person check stays waiting.
            if (pin!.idState == IdState.unconfirmed) {
              state = IdState.unconfirmed;
            }
          }
        case 'forced':
          verdict = IdentityChange.forced;
          state = IdState.unconfirmed;
          verified = false;
      }
      verdict ??= IdentityChange.quiet;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (verdict == IdentityChange.quiet) {
      if (pin?.idState == IdState.quiet) return IdentityChange.none; // told
      if (pinnedIk == null && (await backupStillBrings?.call() ?? false)) {
        return IdentityChange.none;
      }
      await _ensureRow(pub.userId, serverOldKey, now);
      await _db.customStatement(
        'UPDATE contact_keys SET id_state = ?, updated_at = ? WHERE user_id = ?',
        [IdState.quiet, now, pub.userId],
      );
      _changes.add(pub.userId);
      return IdentityChange.quiet;
    }
    await _ensureRow(pub.userId, serverOldKey, now);
    await _db.customStatement(
      'UPDATE contact_keys SET identity_key = ?, reset_key = ?, id_state = ?, '
      'id_changed_at = ?, '
      '${verified == null ? '' : 'verified = ${verified ? 1 : 0}, '}'
      'updated_at = ? WHERE user_id = ?',
      [pub.identityKey, pub.resetKey, state, f!.time, now, pub.userId],
    );
    _changes.add(pub.userId);
    return verdict;
  }

  Future<void> _ensureRow(String userId, String? oldKey, int now) =>
      _db.customStatement(
        'INSERT OR IGNORE INTO contact_keys (user_id, key, updated_at) '
        'VALUES (?, ?, ?)',
        [userId, oldKey ?? '', now],
      );

  /// Verified in person (QR or digits) against the keys the server shows:
  /// those keys become the pin, `pinned` and verified (D-7a). Clears a
  /// forced block and a quiet line.
  Future<void> verifyIdentity(
    String userId,
    String identityKey,
    String resetKey,
    int publishedAt,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _ensureRow(userId, null, now);
    await _db.customStatement(
      'UPDATE contact_keys SET identity_key = ?, reset_key = ?, id_state = ?, '
      'id_changed_at = ?, verified = 1, updated_at = ? WHERE user_id = ?',
      [identityKey, resetKey, IdState.pinned, publishedAt, now, userId],
    );
    _changes.add(userId);
  }

  static List<int>? _b64(String s) {
    try {
      return s.isEmpty ? null : base64.decode(s);
    } catch (_) {
      return null;
    }
  }

  Future<void> clear() async {
    await _db.customStatement('DELETE FROM contact_keys');
  }

  ContactKey _fromRow(QueryRow r) {
    List<String> previous;
    try {
      previous = (jsonDecode(r.read<String>('previous_keys')) as List)
          .cast<String>();
    } catch (_) {
      previous = const [];
    }
    final since = r.read<int?>('pending_since');
    return ContactKey(
      userId: r.read<String>('user_id'),
      key: r.read<String>('key'),
      previousKeys: previous,
      pendingKey: r.read<String?>('pending_key'),
      pendingSince: since == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(since),
      verified: r.read<int>('verified') == 1,
      notifiedKey: r.read<String?>('notified_key'),
      identityKey: r.data.containsKey('identity_key')
          ? r.read<String?>('identity_key')
          : null,
      resetKey: r.data.containsKey('reset_key')
          ? r.read<String?>('reset_key')
          : null,
      idState: r.data.containsKey('id_state')
          ? r.read<String?>('id_state')
          : null,
      idChangedAt: r.data.containsKey('id_changed_at')
          ? r.read<int?>('id_changed_at')
          : null,
    );
  }
}
