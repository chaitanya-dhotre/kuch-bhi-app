/// Shared helpers for media expiry display.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import '../constants/app_constants.dart';

/// Width/height from the encoded header (no pixel decode); null when [f]
/// isn't a readable picture.
Future<(int, int)?> imageSizeOf(File f) async {
  try {
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await f.readAsBytes(),
    );
    final d = await ui.ImageDescriptor.encoded(buffer);
    final size = (d.width, d.height);
    d.dispose();
    buffer.dispose();
    return size;
  } catch (_) {
    return null;
  }
}

/// C9c: a video's [w]×[h], turned to match its [preview] frame. video_compress
/// swaps the sides of an upright clip and leaves a rotated one's as they are,
/// so its size can lie on its side; the frame is always the right way up.
(int, int) uprightLike((int, int) preview, int w, int h) =>
    (w > h) == (preview.$1 > preview.$2) ? (w, h) : (h, w);

// C10: both rules below are about the SERVER's copy. A file that is on the
// phone always shows, so ask `mediaFullLocalProvider` before saying "expired".

/// Returns true if [expiresAt] is in the past.
bool isExpired(DateTime? expiresAt) {
  if (expiresAt == null) return false;
  return expiresAt.isBefore(DateTime.now());
}

/// True when a [type] message sent at [createdAt] is older than the longest
/// the server keeps that type (any quality, plus a day of slack): its copy is
/// purged for sure, so there is nothing to download. The store cannot tell
/// this itself: a purged record answers 404, which it files as "not landed
/// yet" (queued), so the bubble would wait and offer a retry forever.
bool isPastRetention(String type, DateTime? createdAt) {
  if (createdAt == null) return false;
  final days = switch (type) {
    'image' => math.max(
      AppConstants.retentionPhotoNormalDays,
      AppConstants.retentionPhotoHighDays,
    ),
    'video' => math.max(
      AppConstants.retentionVideoNormalDays,
      AppConstants.retentionVideoHighDays,
    ),
    _ => AppConstants.retentionVoiceDays, // voice notes and documents
  };
  return createdAt.add(Duration(days: days + 1)).isBefore(DateTime.now());
}
