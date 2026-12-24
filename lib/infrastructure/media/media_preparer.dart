// Round 2 wave 4 (D8, big videos): a picked photo or video is shrunk here, not
// in the chat that sent it. What is left to do sits in the blob row's meta, so
// a kill halfway is picked up by the normal resume.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../domain/repositories/message_repository.dart' show PickedMedia;
import '../../services/media_upload_service.dart';
import '../../services/upload_progress.dart';
import '../../services/video_plan.dart';

/// The Android side of sending, SendingService.kt.
const sendingChannel = MethodChannel('kuch_bhi/sending');

/// Free storage for the app's files, or null when the phone doesn't say.
Future<int?> freeStorageBytes() async {
  try {
    return await sendingChannel.invokeMethod<int>('freeBytes');
  } catch (_) {
    return null;
  }
}

/// Never filled up by the app: the phone itself needs some room.
const kSpareBytes = 50 * 1024 * 1024;

/// Nothing gets it under the server's limit.
class MediaTooBig implements Exception {
  const MediaTooBig();
}

/// The phone has [missing] bytes too few to shrink it.
class NoSpaceLeft implements Exception {
  const NoSpaceLeft(this.missing);
  final int missing;
}

/// What is still to be done to a source file, as the blob row's meta keeps it.
class PreparePlan {
  const PreparePlan({
    required this.type,
    required this.quality,
    this.seconds = 0,
    this.start,
    this.end,
    this.length,
    this.format,
  });

  PreparePlan.of(PickedMedia m, this.quality, {required this.seconds})
    : type = m.type,
      start = m.trimStart,
      end = m.trimEnd,
      length = m.sourceDuration,
      format = m.formatHint;

  factory PreparePlan.fromJson(Map<String, dynamic> j) => PreparePlan(
    type: j['type'] as String,
    quality: j['quality'] as String,
    seconds: j['seconds'] as int? ?? 0,
    start: j['start'] as int?,
    end: j['end'] as int?,
    length: j['length'] as int?,
    format: j['format'] as String?,
  );

  final String type; // 'image' | 'video'
  final String quality;

  /// What is sent of a video, after trimming.
  final int seconds;
  final int? start;
  final int? end;
  final int? length;
  final String? format;

  bool get trimmed =>
      (start ?? 0) > 0 || end != null && length != null && end! < length!;

  /// Room for the result while it is made.
  int get bytes => type == 'video'
      ? (videoSteps(quality, seconds).firstOrNull ?? VideoStep.p480).bytesFor(
          seconds,
        )
      : 5 * 1024 * 1024;

  Map<String, Object?> toJson() => {
    'type': type,
    'quality': quality,
    'seconds': seconds,
    'start': start,
    'end': end,
    'length': length,
    'format': format,
  };
}

/// How much of [m] is sent, in seconds; 0 = not known.
int videoSeconds(PickedMedia m) =>
    (m.trimEnd ?? m.sourceDuration ?? 0) - (m.trimStart ?? 0);

/// Too long for even the smallest size, and not small enough to go as it is:
/// known before any work.
bool videoWontFit(PickedMedia m, int seconds) =>
    videoSteps('normal', seconds).isEmpty &&
    (PreparePlan.of(m, 'normal', seconds: seconds).trimmed ||
        mediaTooBig(m.file));

class MediaPreparer {
  MediaPreparer(this._service, {required this.freeBytes});

  final MediaUploadService _service;

  /// Free storage; null = not known, so not in the way.
  final Future<int?> Function() freeBytes;

  /// The phone shrinks one video at a time.
  Future<void> _videoSlot = Future.value();

  /// Throws [NoSpaceLeft] when [bytes] won't fit, with some to spare.
  Future<void> checkSpace(int bytes) async {
    final free = await freeBytes();
    if (free == null) return;
    final missing = bytes + kSpareBytes - free;
    if (missing > 0) throw NoSpaceLeft(missing);
  }

  /// The file to upload for [source], in [out]. Made once: the next chat that
  /// sends the same source finds it there. [source] itself is kept.
  Future<File> prepare(
    File source,
    PreparePlan plan,
    Directory out,
    UploadTicket ticket,
  ) async {
    if (plan.type == 'video') {
      final before = _videoSlot;
      final mine = Completer<void>();
      _videoSlot = mine.future;
      try {
        await before;
        return await _once(out, ticket, () => _video(source, plan, ticket));
      } finally {
        mine.complete();
      }
    }
    return _once(out, ticket, () async {
      final made = await _service.compressImage(
        source,
        plan.quality,
        formatHint: plan.format,
      );
      if (mediaTooBig(made)) throw const MediaTooBig();
      return made;
    });
  }

  /// Runs [make] unless [out] has its file already. The file is renamed in as
  /// the last step, so a half-made one is never taken for the result.
  Future<File> _once(
    Directory out,
    UploadTicket ticket,
    Future<File> Function() make,
  ) async {
    if (ticket.cancelled) throw const UploadCancelled();
    if (out.existsSync()) {
      for (final f in out.listSync().whereType<File>()) {
        if (!f.path.endsWith('.part')) return f;
      }
    }
    final made = await make();
    if (ticket.cancelled) {
      await made.delete();
      throw const UploadCancelled();
    }
    await out.create(recursive: true);
    final dest = p.join(out.path, p.basename(made.path));
    try {
      return await made.rename(dest);
    } on FileSystemException {
      // The video plugin writes to shared storage, another filesystem.
      final part = await made.copy('$dest.part');
      await made.delete();
      return part.rename(dest);
    }
  }

  Future<File> _video(File source, PreparePlan plan, UploadTicket ticket) async {
    var stuckLeft = 5;
    for (final step in videoSteps(plan.quality, plan.seconds)) {
      // Twice: the plugin's own file, and the copy into the app's files.
      await checkSpace(step.bytesFor(plan.seconds) * 2);
      File? done;
      while (done == null) {
        if (ticket.cancelled) throw const UploadCancelled();
        ticket.onCancel = _service.cancelVideo;
        try {
          done = await _service.compressVideo(
            source,
            step,
            startTime: plan.start,
            endTime: plan.end,
            sourceDuration: plan.length,
            onProgress: ticket.prepared,
          );
        } on VideoStuck {
          debugPrint('[Media] video stuck, try ${6 - stuckLeft} of 5');
          if (--stuckLeft == 0) rethrow;
        } catch (_) {
          if (ticket.cancelled) throw const UploadCancelled();
          rethrow;
        } finally {
          ticket.onCancel = null;
        }
      }
      final made = done;
      final bytes = await made.length();
      // The numbers in video_plan.dart are checked against these lines.
      debugPrint(
        '[Media] shrunk ${plan.seconds}s to ${step.name}: '
        '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB '
        '(planned ${(step.bytesFor(plan.seconds) / (1024 * 1024)).toStringAsFixed(1)})',
      );
      if (!mediaTooBig(made)) return made;
      await made.delete();
    }
    // A long video that is small already goes as it is.
    if (!plan.trimmed && !mediaTooBig(source)) {
      return source.copy('${source.path}.copy${p.extension(source.path)}');
    }
    throw const MediaTooBig();
  }
}
