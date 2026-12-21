import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/network/pocketbase_client.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/tables/app_settings_table.dart';

/// The build that reads scheme 1 (signal-protocol.md §10, P1).
const kSchemeOneBuild = 2;

/// Signal P4: the build whose raise starts scheme 2 in 1:1 chats (§10).
const kSchemeTwoBuild = 5;

/// Signal P5: the build whose raise starts the signed chain and scheme 3 in
/// groups that have their first step (§10).
const kSchemeThreeBuild = 6;

/// Settings keys. `max_min_version_code` survives sign-out (§3); the
/// sign-out wipe clears `last_app_version`, so the next sign-in writes
/// `users.app_version` again at once.
const kMaxMinVersionSetting = 'max_min_version_code';
const kUpdateTextSetting = 'app_config_update_text';
const kLastAppVersionSetting = 'last_app_version';

/// Signal P6 (§10): `app_config.legacy_delete_after` as last read (ISO).
/// Kept once seen: a later empty value doesn't undo it.
const kLegacyDeleteAfterSetting = 'legacy_delete_after';

/// Test builds only (P6 exit check): the dart-define
/// `KB_TEST_LEGACY_DELETE_AFTER`, an ISO date, acts as that phone's legacy
/// deletion date. Empty in every build handed to friends.
const kTestLegacyDeleteAfter =
    String.fromEnvironment('KB_TEST_LEGACY_DELETE_AFTER');

/// Signal P6: [AppConfigService.legacyDatePassed] from the stored setting,
/// for code that has the database but not the service.
Future<bool> legacyDatePassedIn(AppDatabase db) async {
  final at = DateTime.tryParse(kTestLegacyDeleteAfter) ??
      DateTime.tryParse(
          await db.settingsDao.getSetting(kLegacyDeleteAfterSetting) ?? '');
  return at != null && !DateTime.now().isBefore(at);
}

/// The version gate (signal-protocol.md §2 "Which scheme a phone writes",
/// §10). Reads the one `app_config` row, keeps the HIGHEST
/// `min_version_code` ever read (a server that later serves a lower value
/// can't move any chat back: review C1), and says which scheme a send may
/// write. A [ChangeNotifier] so the router redirects to the update screen.
class AppConfigService extends ChangeNotifier {
  AppConfigService({
    required PocketBase Function() pb,
    required AppDatabase db,
    Future<int> Function()? buildNumber,
    DateTime Function()? now,
  })  : _pb = pb,
        _db = db,
        _buildNumber = buildNumber ?? _platformBuild,
        _now = now ?? DateTime.now;

  final PocketBase Function() _pb;
  final AppDatabase _db;
  final Future<int> Function() _buildNumber;
  final DateTime Function() _now;

  static const maxAge = Duration(minutes: 10);

  static Future<int> _platformBuild() async => buildFromVersionCode(
      int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0);

  /// The pubspec build number (`+n`) from Android's versionCode: a
  /// split-per-ABI APK reports `abi * 1000 + n` (arm64 = 2002 for build 2).
  /// The gate and `users.app_version` compare build numbers, never codes.
  static int buildFromVersionCode(int code) => code % 1000;

  int? _min;
  String _updateText = '';
  int? _build;
  DateTime? _legacyDeleteAfter;
  DateTime? _fetchedAt;
  bool _loaded = false;
  Future<void>? _refreshing;

  /// The highest `min_version_code` seen, or null when never read.
  int? get minVersionCode => _min;
  String get updateText => _updateText;
  bool get everRead => _min != null;

  /// Signal P6 (§10): the legacy deletion date has passed. The old key is
  /// then deleted, the forgot-PIN and new-phone checks use the reset key,
  /// and nothing writes `users.public_key`.
  bool get legacyDatePassed {
    final at = _legacyDeleteAfter;
    return at != null && !_now().isBefore(at);
  }

  /// True when this build is below the highest gate seen. Never read →
  /// false (the drain holds sends until the first read instead).
  bool get isBelowMinimum =>
      _min != null && _build != null && _build! < _min!;

  /// Reads the stored highest gate and this build's number. Idempotent.
  Future<void> load() async {
    if (_loaded) return;
    _build ??= await _buildNumber();
    final raw = await _db.settingsDao.getSetting(kMaxMinVersionSetting);
    final stored = raw == null ? null : int.tryParse(raw);
    if (stored != null && (_min == null || stored > _min!)) _min = stored;
    _updateText =
        await _db.settingsDao.getSetting(kUpdateTextSetting) ?? _updateText;
    _legacyDeleteAfter ??= DateTime.tryParse(kTestLegacyDeleteAfter) ??
        DateTime.tryParse(
            await _db.settingsDao.getSetting(kLegacyDeleteAfterSetting) ?? '');
    _loaded = true;
    notifyListeners();
  }

  /// The scheme a send writes in [conversationId], before the chat's floor
  /// (§2): scheme 1 once the highest gate seen reaches P1's build, else 0.
  /// P4 and P5 add schemes 2 and 3 here.
  int writableScheme(String conversationId, {required bool isGroup}) =>
      !isGroup && p4Raised ? 2 : ((_min ?? 1) >= kSchemeOneBuild ? 1 : 0);

  /// The floor every chat starts at from the highest gate seen (§2): from
  /// the P4 raise every 1:1 chat is at least 2 (no fallback: a peer that
  /// can't get scheme 2 makes the send wait), until P5 raises groups.
  int minFloorFromGate(String conversationId, {required bool isGroup}) =>
      !isGroup && p4Raised ? 2 : 0;

  /// Signal P4: the highest gate seen has reached build 5 (§2, §10). The
  /// security code screen then refuses `kuchbhi-sc0:` and the composer shows
  /// "Waiting for Ravi to update" for a peer with no identity key.
  bool get p4Raised => (_min ?? 0) >= kSchemeTwoBuild;

  /// Signal P5: the highest gate seen has reached build 6. Phones write
  /// chain steps and offers only from here (§9), and a group with its
  /// first step writes scheme 3.
  bool get p5Raised => (_min ?? 0) >= kSchemeThreeBuild;

  /// Fetches the row now. With no network (or an error) the last value
  /// read is kept. A lower server value never lowers [minVersionCode].
  Future<void> refresh() {
    final running = _refreshing;
    if (running != null) return running;
    return _refreshing = _refreshNow().whenComplete(() => _refreshing = null);
  }

  Future<void> _refreshNow() async {
    await load();
    final pb = _pb();
    if (!pb.authStore.isValid) return;
    try {
      final row = await pb.collection('app_config').getFirstListItem('');
      final served = row.getIntValue('min_version_code');
      _fetchedAt = _now();
      _updateText = row.getStringValue('update_text');
      await _db.settingsDao.setSetting(kUpdateTextSetting, _updateText);
      if (_min == null || served > _min!) {
        _min = served;
        await _db.settingsDao.setSetting(kMaxMinVersionSetting, '$served');
      }
      final legacy = row.getStringValue('legacy_delete_after');
      final at = DateTime.tryParse(legacy);
      if (at != null && kTestLegacyDeleteAfter.isEmpty) {
        _legacyDeleteAfter = at;
        await _db.settingsDao.setSetting(kLegacyDeleteAfterSetting, legacy);
      }
      notifyListeners();
    } catch (e) {
      debugPrint('[AppConfig] read failed, keeping ${_min ?? 'none'}: $e');
    }
  }

  /// Before a send: refresh when the copy is older than [maxAge], so a send
  /// waits on the network at most once per 10 minutes. Returns false when
  /// the gate has never been read: the drain holds the send.
  Future<bool> readyForSend() async {
    await load();
    final at = _fetchedAt;
    if (at == null || _now().difference(at) >= maxAge) await refresh();
    return everRead;
  }

  /// At each cold start and after each sign-in: writes `users.app_version`
  /// when it differs from the setting `last_app_version`.
  Future<void> writeAppVersion() async {
    await load();
    final pb = _pb();
    final uid = await _db.settingsDao.getSetting(AppSettingsKeys.currentUserId);
    final build = _build;
    if (!pb.authStore.isValid || uid == null || uid.isEmpty || build == null) {
      return;
    }
    if (await _db.settingsDao.getSetting(kLastAppVersionSetting) == '$build') {
      return;
    }
    try {
      await pb.collection('users').update(uid, body: {'app_version': build});
      await _db.settingsDao.setSetting(kLastAppVersionSetting, '$build');
    } catch (e) {
      debugPrint('[AppConfig] app_version write failed: $e');
    }
  }
}

final appConfigProvider = ChangeNotifierProvider<AppConfigService>((ref) {
  final pbClient = ref.watch(pocketbaseClientProvider);
  return AppConfigService(
    pb: () => pbClient.pb,
    db: ref.watch(appDatabaseProvider),
  );
});

/// Signal P4: the highest gate seen has reached build 5 (composer, security
/// code screen). False where `app_config` can't be built (widget tests
/// without a server); tests override it to cover the raise.
final p4RaisedProvider = Provider<bool>((ref) {
  try {
    return ref.watch(appConfigProvider).p4Raised;
  } catch (_) {
    return false;
  }
});

/// Signal P5: the highest gate seen has reached build 6 (§9).
final p5RaisedProvider = Provider<bool>((ref) {
  try {
    return ref.watch(appConfigProvider).p5Raised;
  } catch (_) {
    return false;
  }
});
