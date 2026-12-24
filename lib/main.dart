import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker_android/image_picker_android.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:marionette_flutter/marionette_flutter.dart';

import 'app.dart';
import 'core/config/data_source.dart';
import 'core/config/fake_message_repository.dart';
import 'core/network/pocketbase_client.dart';
import 'core/utils/emoji_fonts.dart';
import 'data/local/database/app_database.dart';
import 'data/local/secure_storage/secure_storage_service.dart';
import 'firebase_options.dart';
import 'features/app_lock/app_lock_controller.dart';
import 'features/app_lock/app_lock_platform.dart';
import 'features/mascot/capy.dart';
import 'features/mascot/capy_look.dart';
import 'infrastructure/media/media_blob_store.dart' show moveMediaOutOfCache;
import 'infrastructure/repositories/message_repository_impl.dart'
    show messageRepositoryProvider;
import 'services/fcm_service.dart';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  await FcmService.handleBackgroundMessage(message);
}

Future<void> main() async {
  // Release fail-loud guard (P3, spec §10): USE_FAKES is a dev mock-build
  // seam only. Throws StateError BEFORE any init / ProviderScope if a
  // release binary was built with USE_FAKES=true. (Pure fn in
  // core/config/data_source.dart — unit-tested both ways there.)
  assertFakesAllowed(release: kReleaseMode, useFakes: useFakes);

  if (kDebugMode) {
    // Marionette: agent-driven app interaction over the VM service —
    // debug builds only (release falls through to the normal binding).
    MarionetteBinding.ensureInitialized();
  } else {
    WidgetsFlutterBinding.ensureInitialized();
  }
  // "Photos and videos" opened the full file browser (PDFs could be picked
  // but never sent). The system photo picker shows only photos, videos and
  // GIFs, and needs no storage permission.
  final picker = ImagePickerPlatform.instance;
  if (picker is ImagePickerAndroid) picker.useAndroidPhotoPicker = true;
  // The bundled emoji font (OFL) and the icons (MIT): their licences show in
  // About → Licences.
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['Noto Color Emoji'],
        await rootBundle.loadString('assets/fonts/NotoEmoji/OFL.txt'));
    yield LicenseEntryWithLineBreaks(['Phosphor Icons'],
        await rootBundle.loadString('assets/fonts/KuchBhiIcons/LICENSE.txt'));
  });

  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);

  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    systemNavigationBarColor: Colors.transparent,
  ));

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // Initialize all critical services before runApp so providers
  // are immediately available without any loading state.
  final secureStorage = SecureStorageService();
  final appLockEntry = await secureStorage.read(key: 'app_lock');
  await AppLockPlatform().setHideInRecents(appLockEntry != null);
  final db            = AppDatabase();
  final pbClient      = await PocketBaseClient.create(secureStorage);
  // K4: key vault + key pair load while the rest of startup runs.
  unawaited(secureStorage.warmKeys().catchError((Object e) {
    debugPrint('[Keys] warm-up failed: $e');
  }));

  await FcmService.init(db, secureStorage);
  await moveMediaOutOfCache(db.mediaBlobDao);
  FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

  // FCM token registration is handled by auth_repository_impl and fcm_service.

  // The capybara starts loading now, so the first page usually has it by its
  // first frame. Never awaited.
  unawaited(CapyPictures.load());
  unawaited(CapyLoader.source);
  startCapyLookClock();

  runApp(
    ProviderScope(
      overrides: [
        // Plain Provider overrides — no AsyncValue, no loading flash.
        secureStorageProvider.overrideWithValue(secureStorage),
        appLockProvider.overrideWith(
          () => AppLockController(
            initialEntry: appLockEntry,
            initiallyLocked: appLockEntry != null,
          ),
        ),
        appDatabaseProvider.overrideWithValue(db),
        pocketbaseClientProvider.overrideWithValue(pbClient),
        // USE_FAKES mock-build seam (spec §10): screens read the Map-backed
        // fake (demo fixtures so home renders rows offline); the real-repo
        // body (PB/Drift/FCM) never runs. Const-folded away when USE_FAKES
        // is not set.
        if (useFakes)
          messageRepositoryProvider.overrideWithValue(
            FakeMessageRepository.demo(),
          ),
      ],
      child: const KuchBhiApp(),
    ),
  );

  // After the first frame, so no phone starts slower for it.
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      final loaded = await loadMissingEmojiFonts();
      debugPrint('[Emoji] ours for: $loaded');
    } catch (e) {
      debugPrint('[Emoji] load failed: $e'); // boxes, as without the fonts
    }
  });
}
