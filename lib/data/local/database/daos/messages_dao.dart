import 'package:drift/drift.dart';
import '../../../../core/constants/app_strings.dart';
import '../../../../core/decrypt/body_cache.dart';
import '../../../../core/utils/chunk_ids.dart';
import '../app_database.dart';
import '../tables/messages_table.dart';
import '../tables/message_receipts_table.dart';

part 'messages_dao.g.dart';

@DriftAccessor(tables: [MessagesTable, MessageReceiptsTable])
class MessagesDao extends DatabaseAccessor<AppDatabase>
    with _$MessagesDaoMixin {
  MessagesDao(super.db);

  /// Reactive stream — emits automatically whenever the table changes.
  /// No limit: shows all cached messages. More are fetched from server
  /// via loadMoreMessages() and saved here, which auto-triggers a re-emit.
  Stream<List<MessagesTableData>> watchMessages(String conversationId) =>
      (select(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.isDeletedForMe.equals(false) &
                t.isDeletedForEveryone.equals(false))
            ..orderBy([
              // Primary: canonical timestamp (server time once synced).
              (t) => OrderingTerm(
                    expression: t.createdAt,
                    mode: OrderingMode.desc,
                  ),
              // Same-second tiebreak (createdAt is stored in whole seconds):
              // serverId, whose op ids sort in send order the same on every
              // device; unsent rows (no serverId) are newest, and among
              // themselves rowid = send order.
              (t) => OrderingTerm(
                    expression: t.serverId,
                    mode: OrderingMode.desc,
                    nulls: NullsOrder.first,
                  ),
              (t) => OrderingTerm(
                    expression: t.rowId,
                    mode: OrderingMode.desc,
                  ),
            ]))
          .watch();

  Future<void> upsertMessage(MessagesTableCompanion msg) =>
      into(messagesTable).insertOnConflictUpdate(msg);

  /// Signal P1 envelope queue (§3 "Receiving"): rows with an envelope still
  /// to open, in order of (chat, sender, created). Rows parked as
  /// `scheme_too_new` wait for a build that reads their scheme.
  Future<List<MessagesTableData>> envelopeQueueRows() =>
      (select(messagesTable)
            ..where((t) =>
                t.scheme.isBiggerOrEqualValue(1) &
                t.decryptState.equals('pending') &
                t.envelope.isNotNull() &
                t.envelope.equals('').not() &
                t.serverId.isNotNull() &
                t.isDeletedForEveryone.equals(false) &
                (t.decryptReason.isNull() |
                    t.decryptReason.equals('scheme_too_new').not()))
            ..orderBy([
              (t) => OrderingTerm(expression: t.conversationId),
              (t) => OrderingTerm(expression: t.senderId),
              (t) => OrderingTerm(expression: t.createdAt),
              (t) => OrderingTerm(expression: t.rowId),
            ]))
          .get();

  /// Signal P1: a row's open verdict (state + reason) by local id.
  Future<void> setDecryptVerdict(
          String localId, String state, String? reason) =>
      (update(messagesTable)..where((t) => t.localId.equals(localId))).write(
        MessagesTableCompanion(
          decryptState: Value(state),
          decryptReason: Value(reason),
        ),
      );

  /// The row whose local id is [id], else whose server id is [id] (a quote's
  /// parent id is local until its send is acked), as a live stream.
  Stream<MessagesTableData?> watchByAnyId(String id) =>
      (select(messagesTable)
            ..where((t) => t.localId.equals(id) | t.serverId.equals(id))
            ..orderBy([
              (t) => OrderingTerm(
                    expression: t.localId.equals(id),
                    mode: OrderingMode.desc,
                  ),
            ])
            ..limit(1))
          .watchSingleOrNull();

  /// Server ids of this chat's messages deleted for everyone, live. Lists
  /// built from the server (Media tabs, Starred) drop these at once.
  Stream<Set<String>> watchDeletedServerIds(String conversationId) {
    final q = selectOnly(messagesTable)
      ..addColumns([messagesTable.serverId])
      ..where(messagesTable.conversationId.equals(conversationId) &
          messagesTable.isDeletedForEveryone.equals(true) &
          messagesTable.serverId.isNotNull());
    return q
        .map((r) => r.read(messagesTable.serverId)!)
        .watch()
        .map((ids) => ids.toSet())
        .distinct(
            (a, b) => a.length == b.length && a.containsAll(b));
  }

  /// delete-everyone-leftovers B1 sweep: blanks every deleted-for-everyone
  /// row that still holds ciphertext and returns the server ids whose local
  /// media must go (blanked rows plus deleted rows still owning a blob).
  Future<Set<String>> blankDeletedForEveryone() => transaction(() async {
        final rows = await customSelect(
          'SELECT server_id FROM messages_table '
          'WHERE is_deleted_for_everyone = 1 AND server_id IS NOT NULL '
          "AND (encrypted_body != '' OR iv != '' "
          'OR server_id IN (SELECT message_id FROM media_blob_table))',
        ).get();
        // An update always re-emits watchers, even when it changes nothing.
        if (rows.isEmpty) return const <String>{};
        await customUpdate(
          "UPDATE messages_table SET encrypted_body = '', iv = '' "
          'WHERE is_deleted_for_everyone = 1 '
          "AND (encrypted_body != '' OR iv != '')",
          updates: {messagesTable},
        );
        return {for (final r in rows) r.read<String>('server_id')};
      });

  /// Total rows for a conversation (unfiltered) — pins the outbox core
  /// invariants "rollback leaves 0 / echo leaves exactly 1" in tests.
  Future<int> countForConversation(String conversationId) async {
    final cnt = countAll();
    final q = selectOnly(messagesTable)
      ..addColumns([cnt])
      ..where(messagesTable.conversationId.equals(conversationId));
    return (await q.getSingle()).read(cnt) ?? 0;
  }

  /// True when any cached row exists for the conversation (warm vs cold
  /// fetch decision — cold fetches the latest page, warm fetches only the
  /// cursor delta).
  Future<bool> hasAnyMessages(String conversationId) async {
    final row = await (select(messagesTable)
          ..where((t) => t.conversationId.equals(conversationId))
          ..limit(1))
        .getSingleOrNull();
    return row != null;
  }

  /// Existing rows for a batch of server ids (batched-cache flag
  /// preservation). Missing ids are simply absent from the result.
  /// Chunked at 500 — SQLite bind-variable caps (999 on older Android)
  /// made oversized catch-up deltas fail permanently (review I3).
  Future<List<MessagesTableData>> getMessagesByServerIds(
      List<String> serverIds) async {
    if (serverIds.isEmpty) return [];
    final out = <MessagesTableData>[];
    for (final c in chunkIds(serverIds, 500)) {
      out.addAll(await (select(messagesTable)
            ..where((t) => t.serverId.isIn(c)))
          .get());
    }
    return out;
  }

  /// Of [ids], those a locally cancelled send holds: as its server id, or
  /// (create ack skipped by the cancel) as its local id, which is a media
  /// send's server record id, or a text's outbox op id (F-b). Chunked at
  /// 400: two IN lists share the bind cap.
  Future<Set<String>> cancelledSendIds(List<String> ids) async {
    final out = <String>{};
    final outbox = attachedDatabase.outboxTable;
    for (final c in chunkIds(ids, 400)) {
      final texts = await (select(outbox).join([
        innerJoin(messagesTable, messagesTable.localId.equalsExp(outbox.ref)),
      ])
            ..where(outbox.opId.isIn(c) &
                messagesTable.status.equals('cancelled')))
          .get();
      out.addAll(texts.map((r) => r.readTable(outbox).opId));
      final rows = await (select(messagesTable)
            ..where((t) =>
                t.status.equals('cancelled') &
                (t.serverId.isIn(c) | t.localId.isIn(c))))
          .get();
      for (final r in rows) {
        out.add(r.localId);
        if (r.serverId != null) out.add(r.serverId!);
      }
    }
    return out;
  }

  /// #74 tap-down predecrypt: the NEWEST body-rendering rows of a
  /// conversation — same visibility predicate and order as
  /// [watchMessages] so the warmed set matches exactly what the chat
  /// screen is about to build. Media types are excluded server-side of
  /// the limit: their widgets render no body, so they must never consume
  /// window slots or decrypt budget.
  Future<List<MessagesTableData>> recentBodyMessages(
    String conversationId, {
    int limit = 30,
  }) async {
    final q = select(messagesTable)
      ..where((t) =>
          t.conversationId.equals(conversationId) &
          t.isDeletedForMe.equals(false) &
          t.isDeletedForEveryone.equals(false) &
          t.type.isIn(const ['text', 'voice', 'system']))
      ..orderBy([
        (t) => OrderingTerm(
              expression: t.createdAt,
              mode: OrderingMode.desc,
            ),
        (t) => OrderingTerm(
              expression: t.serverId,
              mode: OrderingMode.desc,
              nulls: NullsOrder.first,
            ),
        (t) => OrderingTerm(
              expression: t.rowId,
              mode: OrderingMode.desc,
            ),
      ])
      ..limit(limit);
    return q.get();
  }

  /// C2 (user-scoped receipt reconcile): MY rows that carry a serverId but
  /// whose tick is not yet terminal — across ALL conversations, newest
  /// first. The per-conversation variant walks one conversation; this lets
  /// a light resume cover the quiet ones in one local query.
  Future<List<MessagesTableData>> messagesNeedingReceiptReconcile(
    String senderId, {
    int limit = 100,
  }) async {
    final q = select(messagesTable)
      ..where((t) =>
          t.senderId.equals(senderId) &
          t.serverId.isNotNull() &
          t.serverId.isNotValue('') &
          t.status.isNotValue('read') &
          t.isDeletedForEveryone.equals(false))
      ..orderBy([(t) => OrderingTerm.desc(t.createdAt)])
      ..limit(limit);
    return q.get();
  }

  /// Upsert keyed on serverId (UNIQUE index target). Used by the FCM
  /// background isolate whose rows are deterministic (localId == serverId):
  /// when the main isolate already cached the message under a UUID key,
  /// this UPDATES that row instead of inserting a duplicate bubble.
  Future<void> upsertMessageByServerId(MessagesTableCompanion msg) {
    assert(msg.serverId.present && msg.serverId.value != null);
    return into(messagesTable).insert(
      msg,
      onConflict: DoUpdate(
        // Never rewrite localId on conflict — the existing row keeps its
        // UUID PK; only the content fields update.
        (_) => msg.copyWith(localId: const Value.absent()),
        target: [messagesTable.serverId],
      ),
    );
  }

  /// Deletes any OTHER row already holding [serverId] — called right before
  /// stamping a freshly-sent optimistic row with its server id, so the
  /// UPDATE cannot violate the unique index when the FCM isolate pre-cached
  /// the same message.
  Future<void> deleteByServerIdExcept(String serverId, String keepLocalId) =>
      (delete(messagesTable)
            ..where((t) =>
                t.serverId.equals(serverId) &
                t.localId.equals(keepLocalId).not()))
          .go();

  /// Removes existing rows for a batch of server ids so a following batch
  /// INSERT cannot collide (previously-cached rows hit the PK, FCM bg
  /// placeholders hit the unique serverId index — and ONE collision aborts
  /// the whole Drift batch, dropping the entire fetch). The batch rebuilds
  /// them from companions that carry the preserved flags. Chunked at 500
  /// for the same bind-variable cap as [getMessagesByServerIds].
  Future<void> deleteByServerIds(List<String> serverIds) async {
    if (serverIds.isEmpty) return;
    for (final chunk in chunkIds(serverIds, 500)) {
      await (delete(messagesTable)..where((t) => t.serverId.isIn(chunk)))
          .go();
    }
  }

  /// Stuck non-media rows whose ciphertext never decrypted (review I1:
  /// transient heal failures were previously skipped over forever by the
  /// cursor). Excludes pending optimistic rows (no serverId, `__pending__`
  /// marker) and media (their body is optional).
  ///
  /// T9 (column dropped): the old `decrypted_body IS NULL` filter becomes
  /// the state projection the T7 report ledgered — `decrypt_state IN
  /// ('pending','key_missing')` (exactly the states whose body is absent;
  /// `ready` rows re-decrypt lazily through the provider, `failed` is
  /// terminal, `__pending__`/media excluded as before).
  Future<List<MessagesTableData>> getUndecryptableRows(
      String conversationId,
      {int limit = 40}) =>
      (select(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.serverId.isNotNull() &
                t.isDeletedForMe.equals(false) &
                t.isDeletedForEveryone.equals(false) &
                t.decryptState.isIn(['pending', 'key_missing']) &
                t.type.isNotIn(['image', 'video', 'voice', 'document', 'file']) &
                t.encryptedBody.isNotValue('__pending__'))
            ..orderBy([(t) => OrderingTerm(expression: t.createdAt,
                mode: OrderingMode.desc)])
            ..limit(limit))
          .get();

  Future<MessagesTableData?> getMessageByLocalId(String localId) =>
      (select(messagesTable)..where((t) => t.localId.equals(localId)))
          .getSingleOrNull();

  /// Single row for a serverId — the unique index guarantees one.
  /// Prefers the row whose body is RESIDENT in the session cache (legacy
  /// dupes may exist on devices that haven't run the v6 migration yet —
  /// pre-T9 this preferred a non-null `decryptedBody`; the cache is the
  /// same "already decrypted" predicate post-drop).
  Future<MessagesTableData?> getMessageByServerId(String serverId) async {
    final rows = await (select(messagesTable)
          ..where((t) => t.serverId.equals(serverId)))
        .get();
    if (rows.isEmpty) return null;
    if (rows.length == 1) return rows.first;
    return rows.firstWhere((r) => bodyCache.get(r.localId) != null,
        orElse: () => rows.first);
  }

  /// Looks up a locally-cached system message by exact body (used to guard
  /// against duplicate "X joined the group" bubbles). Plain loop — no
  /// package:collection dependency in this DAO.
  /// [since]: only rows from then on — a re-joiner's first-stint
  /// "X joined the group" must not suppress the new one (rejoin spec).
  Future<MessagesTableData?> findSystemMessage(
      String conversationId, String senderId, String body,
      {DateTime? since}) async {
    final rows = await (select(messagesTable)
          ..where((t) =>
              t.conversationId.equals(conversationId) &
              t.senderId.equals(senderId) &
              t.type.equals('system') &
              (since == null
                  ? const Constant(true)
                  : t.createdAt.isBiggerOrEqualValue(since)))
          ..limit(50))
        .get();
    for (final m in rows) {
      // T9: bodies live in the session cache — compare there (resident-
      // only; a cold cache degrades this guard to "no match", never a
      // false positive).
      if ((bodyCache.get(m.localId) ?? '') == body) return m;
    }
    return null;
  }

  /// A cancelled media send keeps its tombstone ([markCancelledLocally]).
  Future<void> updateMessageStatus(String localId, String status) =>
      (update(messagesTable)
            ..where((t) =>
                t.localId.equals(localId) &
                t.status.equals('cancelled').not()))
          .write(
        MessagesTableCompanion(
          status:    Value(status),
          updatedAt: Value(DateTime.now()),
        ),
      );

  /// Hard-deletes one local row — discardOp's cascade for an op whose
  /// message never reached the server (no server tombstone needed).
  Future<void> deleteByLocalId(String localId) =>
      (delete(messagesTable)..where((t) => t.localId.equals(localId))).go();

  /// Repair/self-heal success lands plaintext together with the state
  /// flip (Task 7): a `key_missing`/`pending` row that just decrypted
  /// reads `decrypt_state='ready'` — otherwise the state would lag the
  /// body until the next full re-cache.
  ///
  /// T9: the plaintext half now lands in the SESSION body cache (spec §3 —
  /// no plaintext at rest); the DB write is the state flip only.
  Future<void> cacheDecryptedBody(String localId, String decrypted) async {
    bodyCache.put(localId, decrypted);
    await (update(messagesTable)..where((t) => t.localId.equals(localId)))
        .write(const MessagesTableCompanion(
      decryptState: Value('ready'),
    ));
  }

  /// Get pending messages for retry.
  Future<List<MessagesTableData>> getPendingMessages() =>
      (select(messagesTable)
            ..where((t) =>
                t.status.equals('pending') | t.status.equals('failed'))
            ..orderBy([(t) => OrderingTerm(expression: t.createdAt)]))
          .get();

  /// Rows whose disappearing clock has run out at [now], which must be
  /// server time: see `ServerClock`.
  Future<List<MessagesTableData>> getExpiredMessages(DateTime now) =>
      (select(messagesTable)
            ..where((t) =>
                t.expiresAt.isNotNull() & t.expiresAt.isSmallerThanValue(now)))
          .get();

  /// Starts the disappearing clock on what others sent me in this chat that
  /// I can actually read. Rows with no timer, or a clock already running, are
  /// left alone. Typed update: it notifies only when a row changed, and a
  /// notify here would re-emit the chat and re-run mark-read forever.
  Future<int> startClockOnIncoming(
    String conversationId,
    String myId,
    DateTime readAt,
  ) =>
      (update(messagesTable)
            ..where((t) =>
                t.disappearAfter.isNotNull() &
                t.expiresAt.isNull() &
                t.decryptState.equals('ready') &
                t.conversationId.equals(conversationId) &
                t.senderId.equals(myId).not()))
          .write(_clockFrom(readAt));

  /// Starts the disappearing clock on one row, same rules.
  Future<int> startClockOnRow(String localId, DateTime readAt) =>
      (update(messagesTable)
            ..where((t) =>
                t.disappearAfter.isNotNull() &
                t.expiresAt.isNull() &
                t.localId.equals(localId)))
          .write(_clockFrom(readAt));

  // expires_at is stored in epoch seconds, like disappear_after.
  Insertable<MessagesTableData> _clockFrom(DateTime at) =>
      MessagesTableCompanion.custom(
        expiresAt: CustomExpression<DateTime>(
          '${at.millisecondsSinceEpoch ~/ 1000} + disappear_after',
        ),
      );

  Future<List<MessagesTableData>> getStarredMessages(String conversationId) =>
      (select(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.isStarred.equals(true) &
                t.isDeletedForEveryone.equals(false)))
          .get();

  Future<List<MessagesTableData>> getPinnedMessages(String conversationId) =>
      (select(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.isPinned.equals(true)))
          .get();

  /// Reactive pinned messages — updates live as pins change locally or sync in.
  Stream<List<MessagesTableData>> watchPinnedMessages(String conversationId) =>
      (select(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.isPinned.equals(true) &
                t.isDeletedForEveryone.equals(false))
            ..orderBy([
              (t) => OrderingTerm(expression: t.createdAt, mode: OrderingMode.desc),
            ]))
          .watch();

  /// Albums (12.5 C4): an album's visible rows in pick order; feeds the
  /// album labels (quote, pinned banner, home preview, collage).
  SimpleSelectStatement<$MessagesTableTable, MessagesTableData> rowsInAlbum(
    String conversationId,
    String albumId,
  ) =>
      select(messagesTable)
        ..where((t) =>
            t.conversationId.equals(conversationId) &
            t.albumId.equals(albumId) &
            t.isDeletedForMe.equals(false) &
            t.isDeletedForEveryone.equals(false))
        ..orderBy([
          (t) => OrderingTerm(expression: t.albumIndex),
          (t) => OrderingTerm(expression: t.createdAt),
          (t) => OrderingTerm(expression: t.localId),
        ]);

  /// #71 Prewarm: the conversation-list preview's row — newest non-deleted
  /// message, exactly the shape/order `conversationLastMessageProvider`
  /// (message_body_provider.dart) watches, so the prewarmed row IS the row
  /// the home list renders. Any type: media/system previews are a constant
  /// widget-layer label and the caller skips non-text rows.
  Future<MessagesTableData?> newestVisibleMessage(String conversationId) =>
      (select(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.isDeletedForEveryone.equals(false) &
                t.isDeletedForMe.equals(false))
            ..orderBy([
              (t) => OrderingTerm(expression: t.createdAt, mode: OrderingMode.desc),
              (t) => OrderingTerm(expression: t.serverId, mode: OrderingMode.desc,
                  nulls: NullsOrder.first),
              (t) => OrderingTerm(expression: t.rowId, mode: OrderingMode.desc),
            ])
            ..limit(1))
          .getSingleOrNull();

  /// C1b: server-authoritative createdAt for a confirmed duplicate-create
  /// recovery. Lands BEFORE the drain-ack stamps serverId — between the
  /// two writes the row is excluded from [maxServerCreatedAt] (serverId
  /// still null), so the watermark can never see a device-clock time.
  Future<void> stampServerCreatedAt(String localId, DateTime createdAt) =>
      (update(messagesTable)..where((t) => t.localId.equals(localId)))
          .write(MessagesTableCompanion(createdAt: Value(createdAt)));

  /// Burst sends: a text row still queued will be created on the server
  /// AFTER an ack that already landed, so lift it to that ack's server time
  /// instead of letting the acked row jump past it. serverId stays null, so
  /// [maxServerCreatedAt] never sees it.
  Future<void> liftQueuedTextSends(String conversationId, DateTime floor) =>
      (update(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.serverId.isNull() &
                t.type.isIn(kTextLikeTypes) &
                t.status.equals('pending') &
                t.createdAt.isSmallerThanValue(floor)))
          .write(MessagesTableCompanion(createdAt: Value(floor)));

  /// [liftQueuedTextSends] for a media create ack: every queued row (text or
  /// media) stays behind it.
  Future<void> liftQueuedSends(String conversationId, DateTime floor) =>
      (update(messagesTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.serverId.isNull() &
                t.status.equals('pending') &
                t.createdAt.isSmallerThanValue(floor)))
          .write(MessagesTableCompanion(createdAt: Value(floor)));

  /// Media send, message create acked: the row takes its server id (= its
  /// pre-assigned localId), the server's created and the body stub. Skips a
  /// row cancelled meanwhile; returns the rows written (0 = cancelled/gone).
  Future<int> stampMediaCreateAck(
    String localId, {
    required DateTime serverCreated,
    required String encryptedBody,
    required String iv,
    int? disappearAfter,
  }) =>
      (update(messagesTable)
            ..where((t) =>
                t.localId.equals(localId) &
                t.isDeletedForEveryone.equals(false)))
          .write(MessagesTableCompanion(
        serverId: Value(localId),
        createdAt: Value(serverCreated),
        encryptedBody: Value(encryptedBody),
        iv: Value(iv),
        disappearAfter: Value(disappearAfter),
        updatedAt: Value(DateTime.now()),
      ));

  /// Media send, upload done. Same cancel guard as [stampMediaCreateAck].
  /// A receipt may already have moved the row to delivered/read: only a
  /// pending/failed status becomes sent, never a downgrade.
  Future<int> markMediaSent(String localId, String mediaId) async {
    final n = await (update(messagesTable)
          ..where((t) =>
              t.localId.equals(localId) &
              t.isDeletedForEveryone.equals(false)))
        .write(MessagesTableCompanion(
      mediaId: Value(mediaId),
      updatedAt: Value(DateTime.now()),
    ));
    await (update(messagesTable)
          ..where((t) =>
              t.localId.equals(localId) &
              t.status.isIn(const ['pending', 'failed'])))
        .write(const MessagesTableCompanion(status: Value('sent')));
    return n;
  }

  /// Cancelled media send: hidden at once ([watchMessages] filters it); the
  /// row stays until the server copy is marked too, so an offline cancel
  /// survives a restart. Status `cancelled` is the tombstone: a fetch or a
  /// live update of the server copy (not marked yet) keeps the row hidden,
  /// and [updateMessageStatus] never overwrites it.
  Future<void> markCancelledLocally(String localId) =>
      (update(messagesTable)..where((t) => t.localId.equals(localId)))
          .write(const MessagesTableCompanion(
        isDeletedForEveryone: Value(true),
        status: Value('cancelled'),
      ));

  /// Own media rows still to upload (or whose cancel still has to reach the
  /// server), oldest first.
  Future<List<MessagesTableData>> pendingOwnMedia(String myId) =>
      (select(messagesTable)
            ..where((t) =>
                t.senderId.equals(myId) &
                t.status.isIn(const ['pending', 'cancelled']) &
                t.type.isIn(const ['image', 'video', 'voice', 'document']))
            ..orderBy([
              (t) => OrderingTerm(expression: t.createdAt),
              (t) => OrderingTerm(expression: t.rowId),
            ]))
          .get();

  /// F2b: newest server-backed message timestamp — the LOCAL watermark the
  /// resume delta query filters from. Device clock never participates
  /// (same rule as sync_cursor.dart: server time only).
  Future<DateTime?> maxServerCreatedAt() async {
    final q = selectOnly(messagesTable)
      ..addColumns([messagesTable.createdAt.max()])
      ..where(messagesTable.serverId.isNotNull());
    final row = await q.getSingle();
    return row.read(messagesTable.createdAt.max());
  }

  // ── Receipts ───────────────────────────────────────────────────

  Future<void> upsertReceipt(MessageReceiptsTableCompanion receipt) =>
      into(messageReceiptsTable).insertOnConflictUpdate(receipt);

  Future<List<MessageReceiptsTableData>> getReceiptsForMessage(
          String messageLocalId) =>
      (select(messageReceiptsTable)
            ..where((t) => t.messageLocalId.equals(messageLocalId)))
          .get();
}
