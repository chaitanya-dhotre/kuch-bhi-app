import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:share_plus/share_plus.dart';

import '../../../data/local/database/app_database.dart';
import '../../../data/local/database/tables/media_blob_table.dart';
import '../../../infrastructure/media/media_blob_store.dart' show localBlobFile;
import '../../chat/providers/chat_provider.dart';

/// Why a full-file load came back empty, as far as the blob row tells.
/// [failedCheck]: the file isn't the one that was sent (the store's `verify`).
enum MediaBlobStatus { other, expired, deadLink, cantDecrypt, failedCheck }

/// D4: a read-only look at the blob row (no write, no pipeline call). The
/// store never retries a `failed` blob, so these two get no Try again.
final mediaBlobStatusProvider = FutureProvider.autoDispose
    .family<MediaBlobStatus, MediaRef>((ref, r) async {
      final row = await ref
          .read(appDatabaseProvider)
          .mediaBlobDao
          .byId(r.blobId);
      if (row?.state != BlobState.failed) return MediaBlobStatus.other;
      return switch (row!.errorClass) {
        'expired' => MediaBlobStatus.expired,
        'dead_link' => MediaBlobStatus.deadLink,
        'decrypt' => MediaBlobStatus.cantDecrypt,
        'verify' => MediaBlobStatus.failedCheck,
        _ => MediaBlobStatus.other,
      };
    });

/// The full file when it is already decrypted on disk, else null. Read-only:
/// it watches the blob row and never starts a download. Pass a full-file ref.
final mediaFullLocalProvider = StreamProvider.autoDispose
    .family<File?, MediaRef>(
      (ref, r) => ref
          .read(appDatabaseProvider)
          .mediaBlobDao
          .watchById(r.blobId)
          .map(localBlobFile),
    );

/// F1: save and share, behind one provider so tests never hit a plugin.
class MediaActions {
  const MediaActions();

  /// Returns false when gallery access is refused.
  Future<bool> save(String path, {required bool video}) async {
    if (!await Gal.hasAccess() && !await Gal.requestAccess()) return false;
    video ? await Gal.putVideo(path) : await Gal.putImage(path);
    return true;
  }

  Future<void> share(String path) => Share.shareXFiles([XFile(path)]);
}

final mediaActionsProvider = Provider<MediaActions>(
  (ref) => const MediaActions(),
);
