import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/decrypt/device_key_store.dart';
import '../core/network/pocketbase_client.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/content_key_store.dart';
import '../data/local/database/signal_store.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import 'envelope_inbox.dart';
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
  );
});

final envelopeInboxProvider = Provider<EnvelopeInbox>((ref) {
  PocketBaseClient client() => ref.read(pocketbaseClientProvider);
  final storage = ref.read(secureStorageProvider);
  return EnvelopeInbox(
    server: PbEnvelopeServer(client, storage.getCurrentUserId),
    sessions: ref.read(sessionServiceProvider),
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
