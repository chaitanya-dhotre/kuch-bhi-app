import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/local/database/app_database.dart';
import '../../../data/local/database/tables/outbox_table.dart';

/// Reactive outbox rows for ONE conversation (spec §5.2 / Task 4).
///
/// The chat list watches this so each message bubble can locate its own op
/// by `ref == message.localId`; when that row is `failedTerminal` the bubble
/// renders the stuck-message banner (Retry / Discard). Emits on every
/// outbox change (enqueue, FSM write, discard) — one shared stream per
/// conversation, same pattern as [messagesProvider] (chat_provider.dart).
///
/// A stream-open failure surfaces as [AsyncValue.error]; bubbles read
/// `.value ?? const []`, so a broken DB means "no banner", never a crash.
final outboxStatusProvider =
    StreamProvider.family<List<OutboxTableData>, String>((ref, conversationId) {
  final db = ref.read(appDatabaseProvider);
  return (db.select(db.outboxTable)
        ..where((t) => t.conversationId.equals(conversationId)))
      .watch();
});

/// E1 (mascot bath banner): texts still waiting to go, across all chats —
/// `text_send` rows in `queued` or `sending`. Media uploads are not counted
/// (spec decision 3).
/// Auto-disposed: only the visible bath banner listens, so nothing stays open
/// while online.
final queuedCountProvider = StreamProvider.autoDispose<int>((ref) {
  final db = ref.read(appDatabaseProvider);
  final t = db.outboxTable;
  final count = t.opId.count();
  final q = db.selectOnly(t)
    ..addColumns([count])
    ..where(t.kind.equals('text_send') &
        t.state.isInValues([OutboxState.queued, OutboxState.sending]));
  return q.map((row) => row.read(count) ?? 0).watchSingle();
});

/// C3: own photos, videos, voice notes and files still waiting to upload,
/// across all chats. Only the offline banner reads it, so it opens (and
/// closes) with it.
final mediaWaitingProvider = StreamProvider.autoDispose<int>((ref) {
  final db = ref.read(appDatabaseProvider);
  return db
      .customSelect(
        'SELECT COUNT(*) AS n FROM media_blob_table b '
        'JOIN messages_table m ON m.local_id = b.message_id '
        "WHERE b.upload_pending = 1 AND b.blob_id LIKE '%\\_f' ESCAPE '\\' "
        "AND m.status = 'pending'",
        readsFrom: {db.mediaBlobTable, db.messagesTable},
      )
      .watchSingle()
      .map((row) => row.read<int>('n'));
});

/// Own messages of ONE chat that wait to go (texts and media), and the ids of
/// those that failed for good, oldest first. A media send fails on its row, a
/// text on its outbox op.
final chatUnsentProvider = StreamProvider.autoDispose
    .family<({int waiting, List<String> failed}), String>((ref, chatId) {
  final db = ref.read(appDatabaseProvider);
  return db
      .customSelect(
        "SELECT m.local_id AS id, (m.status = 'failed' OR "
        "COALESCE(o.state, '') = 'failedTerminal') AS failed "
        'FROM messages_table m LEFT JOIN outbox_table o '
        "ON o.ref = m.local_id AND o.kind = 'text_send' "
        'WHERE m.conversation_id = ?1 AND m.is_deleted_for_everyone = 0 '
        "AND m.is_deleted_for_me = 0 AND (m.status = 'failed' "
        "OR o.state IN ('queued', 'sending', 'failedTerminal') "
        "OR (m.status = 'pending' AND EXISTS (SELECT 1 FROM media_blob_table b "
        'WHERE b.message_id = m.local_id AND b.upload_pending = 1 '
        "AND b.blob_id LIKE '%\\_f' ESCAPE '\\'))) "
        'ORDER BY m.created_at',
        variables: [Variable.withString(chatId)],
        readsFrom: {db.messagesTable, db.outboxTable, db.mediaBlobTable},
      )
      .watch()
      .map((rows) {
        final failed = [
          for (final r in rows)
            if (r.read<bool>('failed')) r.read<String>('id'),
        ];
        return (waiting: rows.length - failed.length, failed: failed);
      });
});
