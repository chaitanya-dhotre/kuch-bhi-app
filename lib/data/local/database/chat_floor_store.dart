import 'package:drift/drift.dart';

import 'app_database.dart';

/// Per-chat scheme floors (signal-protocol.md §2 "The scheme floor",
/// schema v18). A phone never writes below its chat's floor; a row below the
/// floor whose server `created` is later than [ChatFloor.firstAt] is
/// `failed` with `below_floor` (the downgrade defence, review C1).
/// Raw SQL like [ContactKeyStore]. Not secret, so not sealed.
class ChatFloor {
  const ChatFloor(this.scheme, this.firstAt);

  final int scheme;

  /// Server `created` time (ms) of the first row at [scheme].
  final int firstAt;
}

class ChatFloorStore {
  ChatFloorStore(this._db);

  final AppDatabase _db;

  static const createSql =
      'CREATE TABLE IF NOT EXISTS chat_floors (conversation TEXT PRIMARY KEY, '
      'scheme INTEGER NOT NULL, first_at INTEGER NOT NULL)';

  Future<ChatFloor?> get(String conversation) async {
    final r = await _db.customSelect(
        'SELECT scheme, first_at FROM chat_floors WHERE conversation = ?',
        variables: [Variable.withString(conversation)]).getSingleOrNull();
    return r == null
        ? null
        : ChatFloor(r.read<int>('scheme'), r.read<int>('first_at'));
  }

  /// All floors above 0, for the decrypt pass's batch check.
  Future<Map<String, ChatFloor>> all() async {
    final rows = await _db
        .customSelect('SELECT * FROM chat_floors WHERE scheme > 0')
        .get();
    return {
      for (final r in rows)
        r.read<String>('conversation'):
            ChatFloor(r.read<int>('scheme'), r.read<int>('first_at')),
    };
  }

  /// Raises the floor to [scheme]; never lowers it. [createdMs] is the
  /// server `created` time of the first row at the new floor.
  Future<void> raise(String conversation, int scheme, int createdMs) =>
      _db.customStatement(
        'INSERT INTO chat_floors (conversation, scheme, first_at) '
        'VALUES (?, ?, ?) ON CONFLICT(conversation) DO UPDATE SET '
        'scheme = excluded.scheme, first_at = excluded.first_at '
        'WHERE excluded.scheme > chat_floors.scheme',
        [conversation, scheme, createdMs],
      );

  /// The higher of the stored floor and the minimum the highest gate seen
  /// implies ([minFromGate]).
  Future<int> floorFor(String conversation, int minFromGate) async {
    final f = (await get(conversation))?.scheme ?? 0;
    return f > minFromGate ? f : minFromGate;
  }
}
