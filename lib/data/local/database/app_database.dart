import 'dart:io';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/decrypt/body_cache.dart';
import 'backup_queue_store.dart';
import 'chain_store.dart';
import 'chat_floor_store.dart';
import 'contact_key_store.dart';
import 'content_key_store.dart';
import 'signal_store.dart';
import 'migrations/dedup_sql.dart';
import 'tables/users_table.dart';
import 'tables/conversations_table.dart';
import 'tables/conversation_members_table.dart';
import 'tables/messages_table.dart';
import 'tables/message_receipts_table.dart';
import 'tables/message_media_table.dart';
import 'tables/friendships_table.dart';
import 'tables/friend_requests_table.dart';
import 'tables/reactions_table.dart';
import 'tables/app_settings_table.dart';
import 'tables/message_drafts_table.dart';
import 'tables/outbox_table.dart';
import 'tables/media_blob_table.dart';
import 'daos/users_dao.dart';
import 'daos/conversations_dao.dart';
import 'daos/messages_dao.dart';
import 'daos/friends_dao.dart';
import 'daos/settings_dao.dart';
import 'daos/outbox_dao.dart';
import 'daos/media_blob_dao.dart';

part 'app_database.g.dart';

@DriftDatabase(
  tables: [
    UsersTable,
    ConversationsTable,
    ConversationMembersTable,
    MessagesTable,
    MessageReceiptsTable,
    MessageMediaTable,
    FriendshipsTable,
    FriendRequestsTable,
    ReactionsTable,
    AppSettingsTable,
    MessageDraftsTable,
    OutboxTable,
    MediaBlobTable,
  ],
  daos: [
    UsersDao,
    ConversationsDao,
    MessagesDao,
    FriendsDao,
    SettingsDao,
    OutboxDao,
    MediaBlobDao,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(_openConnection());

  /// In-memory constructor for unit tests — no path_provider / platform
  /// channels, no persistence.
  // Synchronous stream close: a widget test that watches a query must not
  // end with Drift's close timer still pending.
  AppDatabase.test()
      : super(DatabaseConnection(
          NativeDatabase.memory(),
          closeStreamsSynchronously: true,
        ));

  /// Test-only: run the REAL migration strategy (onCreate/onUpgrade) against
  /// a caller-owned executor — Task 9's migration proof opens a pre-seeded
  /// v9 file here so the 9→10 path is exercised, not just code-inspected.
  @visibleForTesting
  AppDatabase.forExecutor(super.executor);

  @override
  int get schemaVersion => 22;

  /// Audit F3 pins (raw-SQL table, see [ContactKeyStore]).
  late final ContactKeyStore contactKeys = ContactKeyStore(this);

  /// Signal P1 per-chat scheme floors (raw-SQL table, see [ChatFloorStore]).
  late final ChatFloorStore chatFloors = ChatFloorStore(this);

  /// Signal P5 chain steps (raw-SQL table, see [ChainStore]).
  late final ChainStore chain = ChainStore(this);

  /// Signal P1 raw-SQL tables, created in onCreate and the 17 → 18 step.
  Future<void> _createSignalP1Tables() async {
    for (final sql in ContentKeyStore.createSql) {
      await customStatement(sql);
    }
    await customStatement(ChatFloorStore.createSql);
  }

  /// Signal P2 raw-SQL tables (see [SignalStore]), created in onCreate and
  /// the 18 → 19 step.
  Future<void> _createSignalP2Tables() async {
    for (final sql in SignalStore.createSql) {
      await customStatement(sql);
    }
  }

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          await customStatement(ContactKeyStore.createSql);
          await _createSignalP1Tables();
          await _createSignalP2Tables();
          await customStatement(BackupQueueStore.createSql);
          await customStatement(ChainStore.createSql);
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            await m.addColumn(messagesTable, messagesTable.mediaId);
          }
          if (from < 3) {
            await m.addColumn(
                conversationsTable, conversationsTable.onlyAdminsCanMessage);
          }
          if (from < 4) {
            await m.addColumn(
                conversationMembersTable, conversationMembersTable.role);
          }
          if (from < 5) {
            await m.addColumn(
                conversationsTable, conversationsTable.unreadCount);
            await m.addColumn(
                conversationsTable, conversationsTable.lastReadLocalId);
          }
          if (from < 6) {
            // Duplicate rows (FCM background-isolate races) would break
            // UNIQUE index creation — dedupe first, then build the index.
            await customStatement(DedupBeforeUniqueIndex.sql);
            await customStatement(
                'CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_server_id '
                'ON messages_table (server_id)');
          }
          if (from < 7) {
            // Offline-first: the Drift table IS the outbox queue (spec §5.2).
            await m.createTable(outboxTable);
          }
          if (from < 8) {
            // MediaBlobStore FSM rows (spec §5.3 / §9) — sole writer.
            await m.createTable(mediaBlobTable);
          }
          if (from < 9) {
            // Always-commit policy (Task 7, spec §5.1): decrypt_state
            // defaults 'ready' so legacy rows (they carry decrypted_body)
            // read as decryptable; key_id nullable — Task 8 wires it.
            await m.addColumn(messagesTable, messagesTable.decryptState);
            await m.addColumn(messagesTable, messagesTable.keyId);
          }
          if (from < 10) {
            // Task 9 (spec §3): no plaintext at rest — the decrypted_body
            // column is DROPPED. Before dropping, seed the SESSION body
            // cache for in-flight optimistic rows (`__pending__` / empty
            // ciphertext whose ONLY body copy is the column): without this
            // the upgrade would orphan queued sends (their plaintext dies
            // with the column and the drain reads the cache). Memory-only
            // — wiped on backgrounding/logout like every other body.
            final inFlight = await customSelect(
              'SELECT local_id, decrypted_body FROM messages_table '
              'WHERE decrypted_body IS NOT NULL AND '
              "(encrypted_body = '' OR encrypted_body = '__pending__')",
              readsFrom: {messagesTable},
            ).get();
            for (final r in inFlight) {
              final plain = r.read<String?>('decrypted_body');
              if (plain != null) {
                bodyCache.put(r.read<String>('local_id'), plain);
              }
            }
            // The getter is gone from the table class (fresh installs
            // never create it) — drop by literal on existing installs.
            await customStatement(
                'ALTER TABLE messages_table DROP COLUMN decrypted_body');
          }
          if (from < 11) {
            // P7 (spec §3, user ruling: plaintext previews at rest = merge
            // blocker): BOTH preview columns are DROPPED. Previews now
            // derive on read — conversation tiles from the newest message
            // row via `messageBodyProvider`, reply quotes from the parent
            // row via the same provider — so there is no durable plaintext
            // to keep and nothing to seed into the session cache (unlike
            // v10's in-flight bodies, previews are reproducible from the
            // ciphertext + key at any time).
            //
            // Guarded by a `sqlite_master` read: a partial/minimal DB (the
            // v9 migration fixture carries only `messages_table`) must not
            // blow up on a table it never had.
            Future<void> dropPreviewColumn(
                String table, String column) async {
              final ddl = await customSelect(
                      "SELECT sql FROM sqlite_master "
                      "WHERE type='table' AND name='$table'")
                  .getSingleOrNull();
              if (ddl == null) return; // table absent in this DB
              if (!ddl.read<String>('sql').contains('"$column"')) return;
              final stmt = 'ALTER TABLE $table DROP COLUMN $column';
              // DDL needs an EXCLUSIVE lock and the FCM background isolate
              // (firebaseMessagingBackgroundHandler) opens its OWN
              // AppDatabase on the same file — observed losing the race on
              // emulator-5554 as SQLITE_BUSY "database is locked", which
              // then re-ran this migration on EVERY subsequent open. The
              // connection-level `busy_timeout` (see _openConnection) is
              // the primary fix; this bounded retry is the belt-and-braces
              // for a foreign transaction that outlasts the timeout.
              for (var attempt = 0;; attempt++) {
                try {
                  await customStatement(stmt);
                  return;
                } catch (e) {
                  final msg = e.toString();
                  final locky =
                      msg.contains('locked') || msg.contains('busy');
                  if (!locky || attempt >= 9) rethrow;
                  await Future<void>.delayed(
                      const Duration(milliseconds: 200));
                }
              }
            }

            await dropPreviewColumn('messages_table', 'reply_preview');
            await dropPreviewColumn(
                'conversations_table', 'last_message_preview');
          }
          if (from < 12) {
            // Media metadata on the blob row (media-send C3). Same
            // sqlite_master guard as v11: the minimal migration fixtures
            // carry no media_blob_table.
            final hasBlobs = await customSelect(
                    "SELECT 1 FROM sqlite_master "
                    "WHERE type='table' AND name='media_blob_table'")
                .getSingleOrNull();
            if (hasBlobs != null) {
              await m.addColumn(mediaBlobTable, mediaBlobTable.meta);
            }
          }
          if (from < 13) {
            // Albums: two nullable columns, existing rows read null. Same
            // guard as v12 (the v11 fixture carries no messages_table).
            final hasMessages = await customSelect(
                    "SELECT 1 FROM sqlite_master "
                    "WHERE type='table' AND name='messages_table'")
                .getSingleOrNull();
            if (hasMessages != null) {
              await m.addColumn(messagesTable, messagesTable.albumId);
              await m.addColumn(messagesTable, messagesTable.albumIndex);
            }
          }
          if (from < 14) {
            // Disappearing fix: every expiry stored so far was a guess from
            // the chat's current timer, stamped on old history too. Clear
            // them once so an update never deletes a message. Same guard as
            // v12 (the v11 fixture carries no messages_table). An older build
            // can reset the version and leave the column: then this already
            // ran, and repeating it would fail every open (or lose clocks).
            final ddl = await customSelect(
                    "SELECT sql FROM sqlite_master "
                    "WHERE type='table' AND name='messages_table'")
                .getSingleOrNull();
            if (ddl != null &&
                !ddl.read<String>('sql').contains('"disappear_after"')) {
              await m.addColumn(messagesTable, messagesTable.disappearAfter);
              await customStatement(
                  'UPDATE messages_table SET expires_at = NULL');
            }
          }
          if (from < 15) {
            // Key-change warning (audit F3, spec F1): pin every cached key
            // silently; the seed guards the minimal fixtures itself.
            await customStatement(ContactKeyStore.createSql);
            await ContactKeyStore.seedFromUsers(this);
          }
          if (from < 16) {
            // Account deletion A6. Same sqlite_master guard as v12/v14: the
            // minimal fixtures may carry no users_table, and an older build
            // can reset the version and leave the column.
            final ddl = await customSelect(
                    "SELECT sql FROM sqlite_master "
                    "WHERE type='table' AND name='users_table'")
                .getSingleOrNull();
            if (ddl != null &&
                !ddl.read<String>('sql').contains('"deleted_at"')) {
              await m.addColumn(usersTable, usersTable.deletedAt);
            }
          }
          if (from < 17) {
            // Domain D-7: cached avatar/icon URLs carry the server name.
            // Guarded per column: the minimal fixtures may lack either.
            const old = 'https://kuch-bhi.duckdns.org';
            const now = 'https://api.kuchbhi.app';
            for (final (table, col) in [
              ('users_table', 'avatar_url'),
              ('conversations_table', 'icon_url'),
            ]) {
              final ddl = await customSelect(
                      "SELECT sql FROM sqlite_master "
                      "WHERE type='table' AND name='$table'")
                  .getSingleOrNull();
              if (ddl != null && ddl.read<String>('sql').contains('"$col"')) {
                await customStatement(
                    "UPDATE $table SET $col = replace($col, '$old', '$now') "
                    "WHERE $col LIKE '$old%'");
              }
            }
          }
          if (from < 18) {
            // Signal P1: how a row's envelope opens, why it isn't ready, and
            // the phone-chosen record id. Guarded per column like v14/v16:
            // the minimal fixtures may lack the table, and an older build
            // can reset the version and leave the columns.
            final ddl = await customSelect(
                    "SELECT sql FROM sqlite_master "
                    "WHERE type='table' AND name='messages_table'")
                .getSingleOrNull();
            if (ddl != null) {
              final sql = ddl.read<String>('sql');
              for (final col in [
                messagesTable.scheme,
                messagesTable.envelope,
                messagesTable.decryptReason,
                messagesTable.recordId,
              ]) {
                if (!sql.contains('"${col.name}"')) {
                  await m.addColumn(messagesTable, col);
                }
              }
            }
            await _createSignalP1Tables();
          }
          if (from < 19) {
            await _createSignalP2Tables(); // signal P2: libsignal state
          }
          if (from < 20) {
            // signal P3: history-backup entries not yet uploaded
            await customStatement(BackupQueueStore.createSql);
          }
          if (from < 21) {
            // signal P4: identity pins on contact_keys (§3)
            await ContactKeyStore.addIdentityColumns(this);
          }
          if (from < 22) {
            // signal P5: each group's checked chain steps (§9)
            await customStatement(ChainStore.createSql);
          }
        },
      );
}

/// Opens the SQLite connection. Runs on a background isolate
/// automatically via drift's lazy initialization.
LazyDatabase _openConnection() {
  return LazyDatabase(() async {
    final dir = await getApplicationDocumentsDirectory();
    final file = File(p.join(dir.path, 'kuch_bhi.sqlite'));
    return NativeDatabase.createInBackground(
      file,
      // P7 device run (emulator-5554): the FCM background isolate opens a
      // SECOND AppDatabase on this same file, and SQLite's default journal
      // mode fails concurrent DDL with SQLITE_BUSY ("database is locked").
      // Waiting beats failing: without this the v11 migration could never
      // land and every later open re-ran it.
      setup: (db) => db.execute('PRAGMA busy_timeout = 5000'),
    );
  });
}

/// Global Riverpod provider for the database.
/// Use this everywhere — never instantiate AppDatabase directly.
final appDatabaseProvider = Provider<AppDatabase>((ref) {
  final db = AppDatabase();
  ref.onDispose(db.close);
  return db;
});
