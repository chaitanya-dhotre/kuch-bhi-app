// Round 2 wave 4: which size a video is shrunk to, so it fits the server's
// limit. Pure numbers, from the shrinking library's own rule:
// 0.14 × width × height × 30 frames.
import 'package:video_compress/video_compress.dart' show VideoQuality;

import '../core/constants/app_constants.dart';

enum VideoStep {
  p1080(VideoQuality.Res1920x1080Quality, 1920 * 1080),
  p720(VideoQuality.Res1280x720Quality, 1280 * 720),
  p540(VideoQuality.Res960x540Quality, 960 * 540),
  p480(VideoQuality.Res640x480Quality, 640 * 480);

  const VideoStep(this.quality, this.pixels);

  final VideoQuality quality;
  final int pixels;

  /// Bytes for [seconds] of it, sound included.
  int bytesFor(int seconds) => (_bitsPerSecond * seconds) ~/ 8;

  /// Phones overshoot what they are asked for, a busy picture more than a calm
  /// one: 15% is planned for. Past that the next step down is tried.
  double get _bitsPerSecond => 0.14 * pixels * 30 * 1.15 + 200000;

  /// The longest video that fits, in whole tens of seconds.
  int get longest => (kMaxMediaBytes * 8 / _bitsPerSecond) ~/ 10 * 10;
}

const kMaxMediaBytes = AppConstants.maxFileSizeMb * 1024 * 1024;

/// The sizes to try for a video of [seconds], best first. Empty = too long
/// for any of them.
List<VideoStep> videoSteps(String quality, int seconds) => [
  for (final step in VideoStep.values)
    if ((quality == 'high' || step != VideoStep.p1080) &&
        seconds <= step.longest)
      step,
];
