import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/decrypt/device_key_store.dart';
import '../core/network/pocketbase_client.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/content_key_store.dart';
import '../data/local/database/signal_store.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import 'app_config_service.dart';
import 'envelope_inbox.dart';
import 'group_chain_service.dart';
import 'sender_key_service.dart';
import 'identity_service.dart';
import 'session_service.dart';

/// Signal P4 services (§8). One instance each per app run.
final signalStoreProvider = Provider<SignalStore>((ref) => SignalStore(
  ref.read(appDatabaseProvider),
  DeviceKeyStore(ref.read(secureStorageProvider)),
));

final identityServiceProvider = Provider<IdentityService>((ref) {
  final db = ref.read(appDatabaseProvider);
  final storage = ref.read(secureStorageProvider);
  PocketBaseClient client() => ref.read(pocketbaseClientProvider);
  final s = IdentityService(
    db: db,
    storage: storage,
    server: PbIdentityServer(client),
    signal: ref.read(signalStoreProvider),
  );
  // B4: a reset or an identity-changing forced ended every other login and
  // cleared fcm_token. Keep the new token, then register push again.
  s.onNewToken = (token) async {
    final pb = client().pb;
    pb.authStore.save(token, pb.authStore.record);
    await db.settingsDao.deleteSetting('last_fcm_token');
    try {
      final uid = await storage.getCurrentUserId();
      final fcm = await FirebaseMessaging.instance.getToken();
      if (uid != null && fcm != null && fcm.isNotEmpty) {
        await pb.collection('users').update(uid, body: {'fcm_token': fcm});
        await db.settingsDao.setSetting('last_fcm_token', fcm);
      }
    } catch (e) {
      debugPrint('[Identity] push token after reset failed: $e');
    }
  };
  return s;
});

final sessionServiceProvider = Provider<SessionService>((ref) {
  final db = ref.read(appDatabaseProvider);
  final storage = ref.read(secureStorageProvider);
  PocketBaseClient client() => ref.read(pocketbaseClientProvider);
  final identity = ref.read(identityServiceProvider);
  final server = PbIdentityServer(client);
  return SessionService(
    db: db,
    signal: ref.read(signalStoreProvider),
    identity: identity,
    keys: ContentKeyStore(db, DeviceKeyStore(storage)),
    server: PbEnvelopeServer(client, storage.getCurrentUserId),
    myId: storage.getCurrentUserId,
    fetchBundle: (uid) async {
      final row = await server.own(uid);
      if (row != null) await identity.applyRow(row);
      return row;
    },
    serverNow: () => client().serverClock.now,
  );
});

/// Signal P5 (§9): the signed chain of each group.
final groupChainServiceProvider = Provider<GroupChainService>((ref) {
  PocketBaseClient client() => ref.read(pocketbaseClientProvider);
  final storage = ref.read(secureStorageProvider);
  return GroupChainService(
    db: ref.read(appDatabaseProvider),
    server: PbChainServer(client),
    identity: ref.read(identityServiceProvider),
    myId: storage.getCurrentUserId,
    raised: () {
      try {
        return ref.read(appConfigProvider).p5Raised;
      } catch (_) {
        return false;
      }
    },
  );
});

/// Signal P5 (§9): sender keys and scheme 3.
final senderKeyServiceProvider = Provider<SenderKeyService>((ref) {
  final storage = ref.read(secureStorageProvider);
  final sessions = ref.read(sessionServiceProvider);
  final s = SenderKeyService(
    db: ref.read(appDatabaseProvider),
    signal: ref.read(signalStoreProvider),
    sessions: sessions,
    chain: ref.read(groupChainServiceProvider),
    myId: storage.getCurrentUserId,
  );
  sessions.groupResendAllowed = s.resendAllowed;
  return s;
});

final envelopeInboxProvider = Provider<EnvelopeInbox>((ref) {
  PocketBaseClient client() => ref.read(pocketbaseClientProvider);
  final storage = ref.read(secureStorageProvider);
  return EnvelopeInbox(
    server: PbEnvelopeServer(client, storage.getCurrentUserId),
    sessions: ref.read(sessionServiceProvider),
    senderKeys: ref.read(senderKeyServiceProvider),
  );
});

/// The owner's own key state for Home (§8 self-check, §10 switch day).
final ownIdentityStatusProvider =
    ChangeNotifierProvider<ValueNotifier<OwnIdentityStatus>>(
      (ref) => ref.read(identityServiceProvider).status,
    );

/// §8 self-check: someone with this login changed this phone's prekeys.
final ownPrekeysTamperedProvider = FutureProvider.autoDispose<bool>((ref) async {
  ref.watch(ownIdentityStatusProvider);
  return await ref
          .read(appDatabaseProvider)
          .settingsDao
          .getSetting(kOwnPrekeysTamperedSetting) !=
      null;
});

/// §4 forced change: the 12 digits Home shows while the operator is needed.
final ownUnlockDigitsProvider = FutureProvider.autoDispose<String?>((ref) async {
  final s = ref.watch(ownIdentityStatusProvider).value;
  if (s != OwnIdentityStatus.waitingForUnlock &&
      s != OwnIdentityStatus.needsOperator) {
    return null;
  }
  return ref.read(identityServiceProvider).unlockDigits();
});

/// Signal P5: one group's chain as this phone checked it; re-emits when the
/// chain changes. Null for a group without a chain (or in tests without a
/// chain service).
final groupChainViewProvider =
    StreamProvider.autoDispose.family<ChainView?, String>((ref, conversationId) async* {
  final GroupChainService c;
  try {
    c = ref.read(groupChainServiceProvider);
  } catch (_) {
    yield null;
    return;
  }
  Future<ChainView?> read() async =>
      await c.hasChain(conversationId) ? await c.view(conversationId) : null;
  yield await read();
  await for (final changed in c.changes) {
    if (changed == conversationId) yield await read();
  }
});

/// Signal P5 (D-7b): members of [conversationId] this phone treats as
/// suspended (a forced key change it hasn't verified).
final suspendedMembersProvider =
    FutureProvider.autoDispose.family<Set<String>, String>((ref, conversationId) async {
  final v = await ref.watch(groupChainViewProvider(conversationId).future);
  if (v == null) return const {};
  final c = ref.read(groupChainServiceProvider);
  return {
    for (final m in v.state.members.values)
      if (await c.suspended(m.user, m.ik)) m.user,
  };
});
