import 'dart:convert';

import 'package:drift/drift.dart';


import '../../../core/constants/app_strings.dart';
import 'app_database.dart';

/// Local chain lines (§2, P5): `sys_ch_<conversation>_<step hash>`. The text
/// is rebuilt from the stored step and the stored names, so no plaintext
/// is kept for it.
const kChainLinePrefix = 'sys_ch_';

/// C13b: this phone's own "You were removed from this group" line. Its text
/// is a constant, so the id alone brings it back after a restart.
const kRemovedLinePrefix = 'sys_rm_';

String chainLineId(String conversation, String hash) => '$kChainLinePrefix${conversation}_$hash';

/// (conversation, hash) of a chain line, or null for any other row.
(String, String)? chainLineRef(String localId) {
  if (!localId.startsWith(kChainLinePrefix)) return null;
  final rest = localId.substring(kChainLinePrefix.length);
  final cut = rest.indexOf('_');
  return cut <= 0 ? null : (rest.substring(0, cut), rest.substring(cut + 1));
}

/// The users a step's line names: (signer, subject).
(String, String?)? chainLineUsers(StoredStep s) {
  try {
    final j = jsonDecode(s.body) as Map<String, dynamic>;
    final sub = j['subject'];
    return ((j['signer'] as Map)['user'] as String, sub is Map ? sub['user'] as String? : null);
  } catch (_) {
    return null;
  }
}

/// The line a step writes, or null for kinds that write none.
String? chainLineText(String kind, String signer, String? subject) => switch (kind) {
  'create' => '$signer created the group',
  'accept' => '$signer joined the group',
  'remove' => '${subject ?? 'Someone'} was removed by $signer',
  'leave' => '$signer left the group',
  'promote' => adminPromotedCopy(subject ?? 'Someone'),
  'demote' => adminDemotedCopy(subject ?? 'Someone'),
  'promote_self' => adminPromotedCopy(signer),
  _ => null,
};

/// One chain step as this phone stored it (§9). [status] is `accepted`,
/// `skipped` (invalid: its seq stays used) or `fork` (a second valid step
/// at a seq). [created] is the server's `created` time, in ms.
class StoredStep {
  const StoredStep({
    required this.conversation,
    required this.seq,
    required this.hash,
    required this.kind,
    required this.body,
    required this.sig,
    required this.status,
  });

  final String conversation;
  final int seq;
  final String hash;
  final String kind;
  final String body;
  final String sig;
  final String status;
}

/// Signal P5: each group's chain steps as fetched and checked (schema 22).
/// Raw SQL like [ContactKeyStore]; steps hold only public keys and
/// signatures, so nothing is sealed.
class ChainStore {
  ChainStore(this._db);
  final AppDatabase _db;

  static const createSql =
      'CREATE TABLE IF NOT EXISTS chain_steps (conversation TEXT NOT NULL, '
      'seq INTEGER NOT NULL, hash TEXT NOT NULL, kind TEXT NOT NULL, '
      'body TEXT NOT NULL, sig TEXT NOT NULL, status TEXT NOT NULL, '
      'PRIMARY KEY (conversation, seq, hash))';

  Future<void> put(StoredStep s) => _db.customStatement(
    'INSERT OR REPLACE INTO chain_steps (conversation, seq, hash, kind, body, '
    'sig, status) VALUES (?, ?, ?, ?, ?, ?, ?)',
    [s.conversation, s.seq, s.hash, s.kind, s.body, s.sig, s.status],
  );

  /// Every step of [conversation], in seq order.
  Future<List<StoredStep>> steps(String conversation) async => [
    for (final r in await _db.customSelect(
      'SELECT * FROM chain_steps WHERE conversation = ? ORDER BY seq, hash',
      variables: [Variable.withString(conversation)],
    ).get())
      StoredStep(
        conversation: r.read<String>('conversation'),
        seq: r.read<int>('seq'),
        hash: r.read<String>('hash'),
        kind: r.read<String>('kind'),
        body: r.read<String>('body'),
        sig: r.read<String>('sig'),
        status: r.read<String>('status'),
      ),
  ];

  /// True when [conversation] has its first step (`create` or `adopt`).
  Future<bool> hasChain(String conversation) async =>
      (await _db.customSelect(
        "SELECT 1 FROM chain_steps WHERE conversation = ? AND seq = 0 "
        "AND status = 'accepted' LIMIT 1",
        variables: [Variable.withString(conversation)],
      ).get()).isNotEmpty;

  Future<StoredStep?> byHash(String conversation, String hash) async {
    final r = await _db.customSelect(
      'SELECT * FROM chain_steps WHERE conversation = ? AND hash = ?',
      variables: [Variable.withString(conversation), Variable.withString(hash)],
    ).getSingleOrNull();
    if (r == null) return null;
    return StoredStep(
      conversation: r.read<String>('conversation'),
      seq: r.read<int>('seq'),
      hash: r.read<String>('hash'),
      kind: r.read<String>('kind'),
      body: r.read<String>('body'),
      sig: r.read<String>('sig'),
      status: r.read<String>('status'),
    );
  }

  Future<void> replaceAll(String conversation, List<StoredStep> steps) =>
      _db.transaction(() async {
        await _db.customStatement(
          'DELETE FROM chain_steps WHERE conversation = ?',
          [conversation],
        );
        for (final s in steps) {
          await put(s);
        }
      });
}
