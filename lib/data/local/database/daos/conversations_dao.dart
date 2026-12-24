import 'package:drift/drift.dart';
import '../app_database.dart';
import '../tables/conversations_table.dart';
import '../tables/conversation_members_table.dart';

part 'conversations_dao.g.dart';

@DriftAccessor(tables: [ConversationsTable, ConversationMembersTable])
class ConversationsDao extends DatabaseAccessor<AppDatabase>
    with _$ConversationsDaoMixin {
  ConversationsDao(super.db);

  Future<void> upsertConversation(ConversationsTableCompanion conv) =>
      into(conversationsTable).insertOnConflictUpdate(conv);

  Stream<List<ConversationsTableData>> watchAllConversations() =>
      (select(conversationsTable)
            ..orderBy([
              (t) => OrderingTerm(
                  expression: t.isPinned, mode: OrderingMode.desc),
              // C13a: a new chat has no message yet; being made is its first
              // activity (NULLs sort last).
              (t) => OrderingTerm(
                  expression: coalesce([t.lastMessageAt, t.createdAt]),
                  mode: OrderingMode.desc),
            ]))
          .watch();

  Future<ConversationsTableData?> getConversationById(String id) =>
      (select(conversationsTable)..where((t) => t.id.equals(id)))
          .getSingleOrNull();

  Stream<ConversationsTableData?> watchConversationById(String id) =>
      (select(conversationsTable)..where((t) => t.id.equals(id)))
          .watchSingleOrNull();

  /// Bumps the conversation's last-activity timestamp only.
  ///
  /// P7 (spec §3): the preview STRING is no longer stored — the tile
  /// derives it from the newest message row at render time. Callers pass
  /// the ordering timestamp; nothing preview-shaped is written.
  Future<void> updateLastMessage(
    String conversationId,
    DateTime timestamp,
  ) =>
      (update(conversationsTable)
            ..where((t) => t.id.equals(conversationId)))
          .write(ConversationsTableCompanion(
        lastMessageAt: Value(timestamp),
        updatedAt:     Value(DateTime.now()),
      ));

  Future<void> setPinned(String id, bool pinned) =>
      (update(conversationsTable)..where((t) => t.id.equals(id))).write(
        ConversationsTableCompanion(isPinned: Value(pinned)),
      );

  /// Mute spec: null = not muted. Local only, like the pin.
  Future<void> setMuteUntil(String id, DateTime? until) =>
      (update(conversationsTable)..where((t) => t.id.equals(id))).write(
        ConversationsTableCompanion(muteUntil: Value(until)),
      );

  // ── Unread badge ──────────────────────────────────────────────

  /// Increment unreadCount if [messageLocalId] is newer than the current
  /// lastReadLocalId — never resets to 0.
  Future<void> bumpUnread(String convId, String messageLocalId) async {
    final conv = await getConversationById(convId);
    if (conv == null) return;
    final lastRead = conv.lastReadLocalId;
    if (lastRead == messageLocalId) {
      // Same message the user already had at the top of the unread window.
      return;
    }
    await (update(conversationsTable)..where((t) => t.id.equals(convId)))
        .write(ConversationsTableCompanion(
      unreadCount: Value(conv.unreadCount + 1),
    ));
  }

  /// Mark conversation read — sets unreadCount to 0 and records the
  /// last-read message localId so subsequent messages can bump correctly.
  Future<void> markRead(String convId, String lastReadLocalId) async {
    await (update(conversationsTable)..where((t) => t.id.equals(convId)))
        .write(ConversationsTableCompanion(
      unreadCount:     Value(0),
      lastReadLocalId: Value(lastReadLocalId),
    ));
  }

  /// Widget sweep D-2: swipe to mark a read chat unread. Local only (no
  /// receipt changes): the row shows a badge of 1 until the chat is opened,
  /// which marks it read as usual. A chat that already has unread messages
  /// keeps its count.
  Future<void> markUnread(String convId) =>
      (update(conversationsTable)
            ..where((t) => t.id.equals(convId) & t.unreadCount.equals(0)))
          .write(const ConversationsTableCompanion(unreadCount: Value(1)));

  /// W17 Undo of [markUnread]: back to read, unless a real message came in
  /// meanwhile (the count moved past the manual 1).
  Future<void> undoMarkUnread(String convId) =>
      (update(conversationsTable)
            ..where((t) => t.id.equals(convId) & t.unreadCount.equals(1)))
          .write(const ConversationsTableCompanion(unreadCount: Value(0)));

  // ── Members ───────────────────────────────────────────────────

  Future<void> upsertMember(ConversationMembersTableCompanion m) =>
      into(conversationMembersTable).insertOnConflictUpdate(m);

  /// Deletes member rows of [conversationId] whose ROW ID is not in
  /// [serverRowIds]. Keyed by row id, not user id: a leave+rejoin creates a
  /// NEW server row for the same user, so the old local row (stale role
  /// 'left', old id) must go or the chat's member gate may pick it.
  Future<void> removeStaleMemberRows(
      String conversationId, Set<String> serverRowIds) {
    if (serverRowIds.isEmpty) return Future.value();
    return (delete(conversationMembersTable)
          ..where((t) =>
              t.conversationId.equals(conversationId) &
              t.id.isNotIn(serverRowIds)))
        .go();
  }

  Future<List<ConversationMembersTableData>> getMembersForConversation(
          String conversationId) =>
      (select(conversationMembersTable)
            ..where((t) =>
                t.conversationId.equals(conversationId) &
                t.role.equals('left').not()))
          .get();

  /// UNFILTERED members of a conversation (includes role='left' rows).
  /// Used by the chat screen's send-gating (`isLeft`/`isMeAdmin`) — the
  /// filtered [getMembersForConversation] drops the current user's own row
  /// once they leave or are removed, which made the gate dead code (#17).
  /// The member-list UI must keep using the filtered variant.
  Future<List<ConversationMembersTableData>> getAllMembersForConversation(
          String conversationId) =>
      (select(conversationMembersTable)
            ..where((t) => t.conversationId.equals(conversationId)))
          .get();

  Future<void> updateLastReadMessage(
    String memberId,
    String messageLocalId,
  ) =>
      (update(conversationMembersTable)
            ..where((t) => t.id.equals(memberId)))
          .write(ConversationMembersTableCompanion(
        lastReadMessageId: Value(messageLocalId),
      ));

  // ── Find direct conversation ───────────────────────────────────

  Future<ConversationMembersTableData?> getMemberByUserAndConv(
    String userId,
    String conversationId,
  ) =>
      (select(conversationMembersTable)
            ..where((t) =>
                t.userId.equals(userId) &
                t.conversationId.equals(conversationId)))
          .getSingleOrNull();

  Future<void> deleteMembersByConversation(String conversationId) =>
      (delete(conversationMembersTable)
            ..where((t) => t.conversationId.equals(conversationId)))
          .go();

  Future<void> deleteConversation(String conversationId) async {
    await deleteMembersByConversation(conversationId);
    await (delete(conversationsTable)
          ..where((t) => t.id.equals(conversationId)))
        .go();
  }

  /// Returns the conversation ID of the existing direct chat between
  /// two users, or null if none exists locally.
  Future<String?> findDirectConversationId(
    String myId,
    String otherId,
  ) async {
    final mine = await (select(conversationMembersTable)
          ..where((t) => t.userId.equals(myId)))
        .get();

    final theirs = await (select(conversationMembersTable)
          ..where((t) => t.userId.equals(otherId)))
        .get();

    final myIds    = mine.map((m)   => m.conversationId).toSet();
    final theirIds = theirs.map((m) => m.conversationId).toSet();
    final common   = myIds.intersection(theirIds);

    String? bestId;
    DateTime? bestLastMessageAt;
    DateTime? bestCreatedAt;

    for (final id in common) {
      final conv = await (select(conversationsTable)
            ..where((t) => t.id.equals(id) & t.type.equals('direct')))
          .getSingleOrNull();
      if (conv == null) continue;

      final candidateLastMessageAt = conv.lastMessageAt;
      final candidateCreatedAt = conv.createdAt;

      final shouldReplace = bestId == null ||
          (candidateLastMessageAt != null &&
              (bestLastMessageAt == null ||
                  candidateLastMessageAt.isAfter(bestLastMessageAt))) ||
          (candidateLastMessageAt == bestLastMessageAt &&
              candidateCreatedAt.isAfter(bestCreatedAt ?? DateTime.fromMillisecondsSinceEpoch(0)));

      if (shouldReplace) {
        bestId = id;
        bestLastMessageAt = candidateLastMessageAt;
        bestCreatedAt = candidateCreatedAt;
      }
    }
    return bestId;
  }

  Future<List<ConversationMembersTableData>> getMembershipsOfUser(String userId) =>
      (select(conversationMembersTable)..where((t) => t.userId.equals(userId))).get();

  Stream<List<ConversationMembersTableData>> watchMembersForConversation(
      String conversationId) =>
      (select(conversationMembersTable)
        ..where((t) => t.conversationId.equals(conversationId)))
          .watch();
}
