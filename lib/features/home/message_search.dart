import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/decrypt/body_cache.dart';
import '../../data/local/database/app_database.dart';
import '../chat/providers/message_body_provider.dart';

/// One message that matched a Home search (widget sweep D-1).
///
/// Ids and metadata only: the matched text is never kept here. The result
/// row reads it again through `messageBodyProvider`, so nothing decrypted
/// outlives the session cache (which is cleared on backgrounding).
class MessageSearchHit {
  const MessageSearchHit({
    required this.localId,
    required this.serverId,
    required this.conversationId,
    required this.senderId,
    required this.createdAt,
  });

  final String localId;
  final String? serverId;
  final String conversationId;
  final String senderId;
  final DateTime createdAt;
}

/// Searches every chat's messages on this phone (widget sweep D-1, "Messages"
/// results on Home).
///
/// The phone keeps no plaintext at rest (spec T9 / §3: the `decrypted_body`
/// column was dropped), so a SQL `LIKE` over message text is impossible: the
/// body column holds ciphertext. This is the in-chat search's
/// decrypt-on-query path widened to all chats:
/// 1. metadata prefilter in Drift: text messages only, not deleted, not
///    terminally undecryptable, not expired, newest first, at most
///    [scanCap] rows;
/// 2. bodies come from the session [BodyCache]; misses are decrypted in
///    chunks of [chunk] through DecryptPass, which only ever writes plaintext
///    to that in-memory cache;
/// 3. each chunk is matched right after its decrypt (the cache is an LRU of
///    500, so a later chunk may evict an earlier one), stopping at [limit]
///    hits.
///
/// Nothing is sent anywhere and nothing is written back to Drift.
class HomeMessageSearch {
  HomeMessageSearch({
    required this.db,
    required this.decrypt,
    BodyCache? cache,
    this.limit = 200,
    this.scanCap = 4000,
    this.chunk = 250,
    DateTime Function()? now,
  }) : cache = cache ?? bodyCache,
       _now = now ?? DateTime.now;

  final AppDatabase db;
  final Future<void> Function(List<String> messageIds) decrypt;
  final BodyCache cache;

  /// Spec W1: results are capped at 200.
  final int limit;

  /// How many of the newest text messages are looked at, at most.
  final int scanCap;
  final int chunk;
  final DateTime Function() _now;

  /// Hits newest first. [isCancelled] is checked between chunks so a newer
  /// keystroke can stop an older search early.
  Future<List<MessageSearchHit>> search(
    String query, {
    bool Function()? isCancelled,
  }) async {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return const [];
    final now = _now();
    final rows =
        await (db.select(db.messagesTable)
              ..where((t) => t.type.equals('text'))
              ..where((t) => t.isDeletedForMe.equals(false))
              ..where((t) => t.isDeletedForEveryone.equals(false))
              ..where((t) => t.decryptState.equals('failed').not())
              ..where(
                (t) =>
                    t.expiresAt.isNull() | t.expiresAt.isBiggerThanValue(now),
              )
              ..orderBy([
                (t) => OrderingTerm(
                  expression: t.createdAt,
                  mode: OrderingMode.desc,
                ),
              ])
              ..limit(scanCap))
            .get();

    final hits = <MessageSearchHit>[];
    for (var start = 0; start < rows.length; start += chunk) {
      if (isCancelled?.call() ?? false) return const [];
      final end = start + chunk > rows.length ? rows.length : start + chunk;
      final part = rows.sublist(start, end);
      final missing = <String>[
        for (final r in part)
          if (cache.get(r.localId) == null &&
              r.encryptedBody.isNotEmpty &&
              r.encryptedBody != '__pending__')
            r.localId,
      ];
      if (missing.isNotEmpty) {
        try {
          await decrypt(missing);
        } catch (_) {
          // A failed batch only means those rows can't match.
        }
      }
      for (final r in part) {
        final body = cache.get(r.localId);
        if (body == null || !body.toLowerCase().contains(needle)) continue;
        hits.add(
          MessageSearchHit(
            localId: r.localId,
            serverId: r.serverId,
            conversationId: r.conversationId,
            senderId: r.senderId,
            createdAt: r.createdAt,
          ),
        );
        if (hits.length >= limit) return hits;
      }
    }
    return hits;
  }
}

final homeMessageSearchProvider = Provider<HomeMessageSearch>((ref) {
  return HomeMessageSearch(
    db: ref.watch(appDatabaseProvider),
    decrypt: (ids) => ref.read(decryptPassProvider).runFor(ids),
  );
});

/// A message the next opened chat should scroll to and flash (D-1: a
/// message hit on Home opens its chat at that message). Set right before the
/// push; the chat reads it once and clears it. Kept out of the route extra,
/// which other code reads as a plain `Conversation`.
final pendingChatJumpProvider =
    StateProvider<({String conversationId, String localId})?>((_) => null);
