// Round 2 C9a: a photo or video is downloaded from its own pill, in the chat.
// This keeps what is on its way, and what a bubble may claim about its file.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show BuildContext;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/widgets/app_toast.dart';
import '../../../infrastructure/media/media_blob_store.dart' show localBlobFile;
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../../infrastructure/repositories/message_repository_impl.dart';
import '../../../services/upload_progress.dart';
import '../../chat/message_offline_policy.dart';
import '../../chat/providers/chat_provider.dart';
import 'media_viewer_providers.dart';

/// One download: running at [progress] (0–1), or stopped without its file.
@immutable
class MediaDownload {
  const MediaDownload(this.progress, {this.failed = false});

  final double progress;
  final bool failed;

  @override
  bool operator ==(Object other) =>
      other is MediaDownload &&
      other.progress == progress &&
      other.failed == failed;

  @override
  int get hashCode => Object.hash(progress, failed);
}

/// Fetches one full file; true once the bubbles can see it too.
final fetchFullMediaProvider = Provider<Future<bool> Function(MediaRef)>(
  (ref) => (r) async {
    final store = (ref.read(messageRepositoryProvider) as MessageRepositoryImpl)
        .mediaBlobStore;
    if (await store.requestBlob(r.blobId, 'pill') == null) return false;
    // The query the bubbles watch: the ring goes when the picture comes.
    await store.dao
        .watchById(r.blobId)
        .firstWhere((row) => localBlobFile(row) != null)
        .timeout(const Duration(seconds: 2), onTimeout: () => null);
    return true;
  },
);

/// Downloads by blob id. No entry = nothing running.
final mediaDownloadsProvider =
    NotifierProvider<MediaDownloads, Map<String, MediaDownload>>(
      MediaDownloads.new,
    );

class MediaDownloads extends Notifier<Map<String, MediaDownload>> {
  /// Asked for from a pill. Others (a reconnect, the viewer) only report.
  final _asked = <String>{};

  @override
  Map<String, MediaDownload> build() {
    final sub = downloadTracker.events.listen((e) {
      final (id, progress) = e;
      if (progress != null) {
        _set(id, MediaDownload(progress));
      } else {
        ref.read(_lastFullLocal).remove(id);
        if (!_asked.contains(id)) _set(id, null);
      }
    });
    ref.onDispose(sub.cancel);
    return const {};
  }

  void _set(String id, MediaDownload? d) => state = {
    for (final e in state.entries)
      if (e.key != id) e.key: e.value,
    id: ?d,
  };

  /// One pill's files, one after another. The finished ones stay in the state
  /// until the last is done, so an album's ring only ever grows.
  Future<void> start(List<MediaRef> refs) async {
    final mine = [
      for (final r in refs)
        if (_asked.add(r.blobId)) r,
    ];
    state = {...state, for (final r in mine) r.blobId: const MediaDownload(0)};
    for (final r in mine) {
      if (!_asked.contains(r.blobId)) continue; // ✕ while it waited
      var ok = false;
      try {
        ok = await ref.read(fetchFullMediaProvider)(r);
      } catch (e) {
        debugPrint('[Media] download failed: ${e.runtimeType}');
      }
      if (!_asked.contains(r.blobId)) continue; // ✕ while it ran
      _set(r.blobId, MediaDownload(ok ? 1 : 0, failed: !ok));
      if (!ok) {
        _asked.remove(r.blobId);
        // Gone or locked for good: the bubble says that instead.
        ref.invalidate(mediaBlobStatusProvider(r));
      }
    }
    for (final r in mine) {
      if (_asked.remove(r.blobId)) _set(r.blobId, null);
    }
  }

  void cancel(List<MediaRef> refs) {
    for (final r in refs) {
      _asked.remove(r.blobId);
      downloadTracker.ticket(r.blobId)?.cancel();
      _set(r.blobId, null);
    }
  }
}

/// The last answer of [mediaFullLocalProvider] per blob: a bubble scrolled
/// back in asks its row again, and must not blink meanwhile.
final _lastFullLocal = Provider<Map<String, File?>>((_) => {});
final _lastEnded = Provider<Map<String, MediaBlobStatus>>((_) => {});

/// What a bubble may say about its full file.
class FullMedia {
  const FullMedia({
    this.file,
    this.asking = false,
    this.missing = false,
    this.download,
    this.ended = MediaBlobStatus.other,
  });

  final File? file;

  /// The first look isn't back yet: show neither a pill nor a sharp preview.
  final bool asking;

  /// Known not to be on the phone (never on a failed look).
  final bool missing;
  final MediaDownload? download;

  /// Why it will never load here; `other` = it still can, null = not looked
  /// up yet, so no pill.
  final MediaBlobStatus? ended;

  bool get running => download != null && !download!.failed;
  bool get failed => download?.failed ?? false;
}

FullMedia watchFullMedia(WidgetRef ref, MediaRef r) {
  final last = ref.read(_lastFullLocal);
  final now = ref.watch(mediaFullLocalProvider(r));
  if (now.hasValue) {
    last[r.blobId] = now.value;
  } else if (now.hasError || !last.containsKey(r.blobId)) {
    return FullMedia(asking: !now.hasError);
  }
  final file = last[r.blobId];
  if (file != null) return FullMedia(file: file);
  ref.watch(isOnlineProvider); // so a tap knows it ([downloadMedia])
  final ended = ref.read(_lastEnded);
  final status = ref.watch(mediaBlobStatusProvider(r));
  if (status.hasValue) ended[r.blobId] = status.requireValue;
  return FullMedia(
    missing: true,
    download: ref.watch(mediaDownloadsProvider.select((m) => m[r.blobId])),
    ended: status.hasError ? MediaBlobStatus.other : ended[r.blobId],
  );
}

/// A tap on a pill, or on the blurred picture around it.
void downloadMedia(BuildContext context, WidgetRef ref, List<MediaRef> refs) {
  if (!(ref.read(isOnlineProvider).valueOrNull ?? true)) {
    showToast(context, kOfflineActionHint);
    return;
  }
  ref.read(mediaDownloadsProvider.notifier).start(refs);
}
