import 'package:flutter/foundation.dart';

import '../core/crypto/inner_payload.dart';
import '../core/crypto/kb_crypto.dart';
import '../core/decrypt/device_key_store.dart';
import '../core/network/pocketbase_client.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/content_key_store.dart';
import '../data/local/database/signal_store.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import 'encryption_service.dart' show openBody;
import 'group_chain_service.dart';
import 'identity_service.dart';
import 'sender_key_service.dart';
import 'session_service.dart';

/// Reads one message's text for its notification, on a copy of the chat's
/// keys (docs/design/pages/notification-text.md §3).
///
/// It saves nothing. It can run beside the open app, and two writers on one
/// chat lose the user's next reply for good. The app opens the same message
/// later, as if nothing had happened.
class MessagePeek {
  MessagePeek(AppDatabase db, SecureStorageService storage,
      {KbCrypto Function()? crypto}) {
    final device = DeviceKeyStore.readOnly(storage);
    PocketBaseClient noServer() => throw StateError('a peek asks nobody');
    final signal = SignalStore(db, device);
    final identity = IdentityService(
      db: db,
      storage: storage,
      server: PbIdentityServer(noServer),
      signal: signal,
      crypto: crypto,
    );
    _keys = ContentKeyStore(db, device);
    _sessions = SessionService(
      db: db,
      signal: signal,
      identity: identity,
      keys: _keys,
      server: PbEnvelopeServer(noServer, storage.getCurrentUserId),
      myId: storage.getCurrentUserId,
    );
    _senderKeys = SenderKeyService(
      db: db,
      signal: signal,
      sessions: _sessions,
      chain: GroupChainService(
        db: db,
        server: PbChainServer(noServer),
        identity: identity,
        myId: storage.getCurrentUserId,
        raised: () => false,
      ),
      myId: storage.getCurrentUserId,
    );
  }

  late final ContentKeyStore _keys;
  late final SessionService _sessions;
  late final SenderKeyService _senderKeys;

  /// The text of [row], or null for anything unusual: then the notification
  /// says "New message".
  Future<String?> text(MessagesTableData row) async {
    final id = row.serverId;
    if (id == null || row.type != 'text' || row.scheme < 1) return null;
    try {
      // The second look: the app opened it meanwhile, which moved the chat's
      // keys past this message.
      final key = await _keys.get(id) ??
          await _fromEnvelope(row, id) ??
          await _keys.get(id);
      if (key == null) return null;
      final body = await openBody(row.encryptedBody, row.iv, key, id);
      return body == null || body.trim().isEmpty ? null : body;
    } catch (e) {
      // Never the error itself: it could quote the text.
      debugPrint('[Peek] not opened: ${e.runtimeType}');
      return null;
    }
  }

  Future<List<int>?> _fromEnvelope(MessagesTableData row, String id) async {
    final envelope = row.envelope;
    if (envelope == null) return null;
    switch (row.scheme) {
      case 2:
        final step = (await _sessions.openCopy(row.senderId, envelope)).step;
        return step == null
            ? null
            : InnerPayload.decode(step.payload,
                    expectId: id, expectChat: row.conversationId)
                .contentKey;
      case 3:
        return (await _senderKeys.openCopy(row)).payload?.contentKey;
      default: // the old format needs other keys, a newer one a newer app
        return null;
    }
  }
}
