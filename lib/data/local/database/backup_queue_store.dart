import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../core/decrypt/device_key_store.dart';
import 'app_database.dart';

/// History-backup entries not yet uploaded (signal-protocol.md §6, schema
/// v20). Each `sealed` value is one entry's JSON, sealed with the device key
/// ([DeviceKeyStore.seal]). Raw SQL like [ContentKeyStore]. Main isolate only.
class BackupQueueStore {
  BackupQueueStore(this._db, this._device);

  final AppDatabase _db;
  final DeviceKeyStore _device;

  /// Run in `onCreate` and in the 19 → 20 upgrade.
  static const createSql =
      'CREATE TABLE IF NOT EXISTS backup_queue (seq INTEGER PRIMARY KEY '
      'AUTOINCREMENT, sealed BLOB NOT NULL, created_at INTEGER NOT NULL)';

  /// Callers run it inside their transaction, so the entry and the mark on
  /// its source land together.
  Future<void> add(Map<String, Object?> entry) async {
    final sealed = await _device.seal(utf8.encode(jsonEncode(entry)));
    await _db.customStatement(
      'INSERT INTO backup_queue (sealed, created_at) VALUES (?, ?)',
      [sealed, DateTime.now().millisecondsSinceEpoch],
    );
  }

  /// The oldest [limit] entries, in order. An entry that no longer opens
  /// (the sealing key was regenerated) comes back as null and is dropped by
  /// the next [remove].
  Future<List<(int seq, Map<String, Object?>? entry)>> oldest(int limit) async {
    final rows = await _db.customSelect(
      'SELECT seq, sealed FROM backup_queue ORDER BY seq LIMIT ?',
      variables: [Variable.withInt(limit)],
    ).get();
    final out = <(int, Map<String, Object?>?)>[];
    for (final r in rows) {
      final open = await _device.open(r.read<Uint8List>('sealed'));
      out.add((
        r.read<int>('seq'),
        open == null
            ? null
            : (jsonDecode(utf8.decode(open)) as Map).cast<String, Object?>(),
      ));
    }
    return out;
  }

  Future<int> count() async => (await _db
          .customSelect('SELECT count(*) AS n FROM backup_queue')
          .getSingle())
      .read<int>('n');

  Future<void> remove(Iterable<int> seqs) async {
    final list = seqs.toList();
    if (list.isEmpty) return;
    await _db.customStatement(
      'DELETE FROM backup_queue WHERE seq IN '
      '(${List.filled(list.length, '?').join(',')})',
      list,
    );
  }

  Future<void> clear() => _db.customStatement('DELETE FROM backup_queue');
}
