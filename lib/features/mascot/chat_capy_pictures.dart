import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'capy_look.dart';
import 'chat_capy_state.dart';

/// The chat capybara's six faces in one look, ready to draw. Held outside
/// Flutter's image cache, which a chat full of photos empties: a face must
/// never be blank for a frame. Home asks for them before a chat can open.
final chatCapyPicturesProvider =
    FutureProvider.family<Map<ChatCapyFace, ui.Image>, CapyLook>((
      ref,
      look,
    ) async {
      Future<ui.Image> load(ChatCapyFace face) async {
        final bytes = await rootBundle.load(
          'assets/mascot/chat/${look.name}/${face.name}.webp',
        );
        final codec = await ui.instantiateImageCodec(
          bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
        );
        final image = (await codec.getNextFrame()).image;
        codec.dispose();
        return image;
      }

      return {for (final face in ChatCapyFace.values) face: await load(face)};
    });
