/// Central location for all app-wide constants.
/// Never hardcode these values anywhere else.
class AppConstants {
  AppConstants._();

  // --- Server ---
  // Signal P1 (§11): test builds point at a server copy with
  // --dart-define=KB_SERVER_URL=http://<laptop>:8090.
  static const String baseUrl = String.fromEnvironment(
    'KB_SERVER_URL',
    defaultValue: 'https://api.kuchbhi.app',
  );
  static const String privacyPolicyUrl = 'https://kuchbhi.app/privacy';

  // --- App ---
  static const String appName = 'Kuch Bhi';

  // --- Groups ---
  static const int maxPinnedMessages = 3;

  // --- Media Limits ---
  static const int maxVoiceMessageSeconds = 300; // 5 minutes
  static const int maxFileSizeMb = 100;
  static const int maxAlbumItems = 20;

  // --- Media quality caps (shown in the one-per-album sheet) ---
  static const int photoNormalMaxPx = 1280;
  static const int photoHighMaxPx = 2560;
  static const String videoNormalQuality = '720p';
  static const String videoHighQuality = '1080p';

  // --- Media Retention (days) ---
  static const int retentionVoiceDays = 60;
  static const int retentionPhotoNormalDays = 60;
  static const int retentionPhotoHighDays = 30;
  static const int retentionVideoNormalDays = 30;
  static const int retentionVideoHighDays = 15;
}

/// Media blob cache hard cap (spec §9) — eviction target: `evictIfNeeded`
/// shrinks the `ready` total back under this figure, LRU-first, skipping
/// the derived-protected set. Tunable via this ONE constant.
const int kMediaCacheMaxBytes = 300 * 1024 * 1024;

/// Watermark (spec §9): once the `ready` total crosses 85% of
/// [kMediaCacheMaxBytes], a DEFERRED (never write-path-awaited)
/// `evictIfNeeded()` is scheduled after the blob write completes.
const double kMediaCacheWatermark = 0.85;
