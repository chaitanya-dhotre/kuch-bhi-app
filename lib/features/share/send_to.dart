// Widget sweep W8b / D-6 / D-13: what the "Send to" picker sends. Every
// send is a new message through the chat's normal path, so text is
// encrypted for each target chat and media is re-uploaded encrypted with
// that chat's key; nothing is re-linked and no plaintext leaves the phone.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/constants/app_strings.dart';
import '../../core/utils/op_id.dart';
import '../../core/decrypt/body_cache.dart';
import '../../domain/entities/conversation.dart';
import '../../domain/entities/message.dart';
import '../../domain/repositories/message_repository.dart';
import '../../infrastructure/media/media_blob_store.dart' show isPrepareSource;
import '../../infrastructure/repositories/message_repository_impl.dart';
import '../../services/media_upload_service.dart';
import '../chat/providers/message_body_provider.dart';
import '../stickers/stickers.dart';
import 'share_payload.dart';

/// D-13: at most this many chats per send.
const kMaxSendTargets = 5;

/// What the picker hands back. [toast] null = a share to one chat: open it
/// and let its composer take the share (12.1 path).
class SendToResult {
  const SendToResult(this.chats, {this.toast, this.error = false});
  final List<Conversation> chats;
  final String? toast;
  final bool error;
}

const _forwardTypes = {
  'text',
  'sticker',
  'image',
  'video',
  'voice',
  'document',
};

/// D-6: a message whose content the phone has (or can fetch) and may send
/// again. Polls, system rows, deleted and undecryptable rows never go.
bool forwardable(Message m) =>
    _forwardTypes.contains(m.type) &&
    !m.isDeletedForEveryone &&
    !m.isDeletedForMe &&
    m.decryptState != 'key_missing' &&
    m.decryptState != 'failed';

/// The media id a row's blob is stored under (same rule as the bubbles).
String? mediaIdOf(Message m) =>
    m.serverId ?? (isOpId(m.localId) ? m.localId : null);

/// One thing to send, already resolved on the phone.
class _Piece {
  _Piece.text(this.text, {this.sticker = false})
    : type = 'text',
      file = null,
      thumb = null,
      albumId = null;
  _Piece.media(this.type, this.file, this.thumb, this.text, this.albumId)
    : sticker = false;

  final String type;
  final String? text;
  final bool sticker;
  final LocalMediaFile? file;
  final LocalMediaFile? thumb;
  final String? albumId;
}

Future<String?> _body(WidgetRef ref, String id) async {
  final hit = bodyCache.get(id);
  if (hit != null) return hit;
  final keepAlive = ref.listenManual(messageBodyProvider(id), (_, _) {});
  try {
    return await ref
        .read(messageBodyProvider(id).future)
        .timeout(const Duration(seconds: 3), onTimeout: () => null);
  } catch (_) {
    return null;
  } finally {
    keepAlive.close();
  }
}

/// Loads each message's text or decrypted file once, oldest first. A row
/// that can't be loaded (expired, offline and never downloaded) is left out.
Future<({List<_Piece> pieces, int missing})> _resolve(
  WidgetRef ref,
  List<Message> messages,
) async {
  final repo = ref.read(messageRepositoryProvider);
  final pieces = <_Piece>[];
  var missing = 0;
  final sorted = [...messages]
    ..sort((a, b) {
      final t = a.createdAt.compareTo(b.createdAt);
      return t != 0 ? t : (a.albumIndex ?? 0).compareTo(b.albumIndex ?? 0);
    });
  for (final m in sorted.where(forwardable)) {
    // Photos and documents carry no body; a voice note's holds its levels.
    final body = m.type == 'image' || m.type == 'document'
        ? null
        : await _body(ref, m.localId);
    if (m.type == 'text' || m.type == 'sticker') {
      if (body == null || body.isEmpty) {
        missing++;
      } else {
        pieces.add(_Piece.text(body, sticker: m.type == 'sticker'));
      }
      continue;
    }
    final id = mediaIdOf(m);
    final file = id == null
        ? null
        : await repo.getDecryptedMedia(m.conversationId, id);
    // A source still being shrunk can be many times the limit.
    if (file == null ||
        !file.file.existsSync() ||
        isPrepareSource(file.file.path)) {
      missing++;
      continue;
    }
    final thumb = m.type == 'image' || m.type == 'video'
        ? await repo.getDecryptedMedia(m.conversationId, id!, thumb: true)
        : null;
    pieces.add(
      _Piece.media(
        m.type,
        file,
        thumb,
        body == null || body.isEmpty ? null : body,
        m.albumId,
      ),
    );
  }
  return (pieces: pieces, missing: missing);
}

/// A private copy for one send: the send moves its file into the media
/// store, so each target chat needs its own. The name is kept (documents
/// show it).
Future<File> _copy(File src, String? name) async {
  final tmp = await getTemporaryDirectory();
  final dir = Directory(p.join(tmp.path, 'send_to', generateOpId()));
  await dir.create(recursive: true);
  return src.copy(p.join(dir.path, name ?? p.basename(src.path)));
}

void _dropCopy(File f) {
  try {
    final dir = f.parent;
    if (p.basename(dir.parent.path) == 'send_to') {
      dir.deleteSync(recursive: true);
    }
  } catch (_) {}
}

Future<void> _sendPieces(
  MessageRepository repo,
  String cid,
  List<_Piece> pieces,
) async {
  var i = 0;
  while (i < pieces.length) {
    final piece = pieces[i];
    if (piece.file == null) {
      i++;
      if (piece.sticker) {
        final id = stickerIdOf(piece.text!);
        if (id != null) {
          await repo.sendSticker(conversationId: cid, stickerId: id);
          continue;
        }
      }
      await repo.sendMessage(conversationId: cid, plaintext: piece.text!);
      continue;
    }
    // An album's rows that came along go as one album again.
    final run = [piece];
    while (piece.albumId != null &&
        i + run.length < pieces.length &&
        pieces[i + run.length].albumId == piece.albumId) {
      run.add(pieces[i + run.length]);
    }
    i += run.length;
    final copies = <File>[];
    try {
      final items = <AlbumSendItem>[];
      for (final it in run) {
        final f = await _copy(it.file!.file, it.file!.fileName);
        copies.add(f);
        File? t;
        if (it.thumb != null && it.thumb!.file.existsSync()) {
          t = await _copy(it.thumb!.file, null);
          copies.add(t);
        }
        items.add((
          mediaType: it.type,
          mediaFile: f,
          thumbnailFile: t,
          durationSeconds: it.file!.durationSeconds,
          durationText: it.text,
          videoWidth: it.file!.width,
          videoHeight: it.file!.height,
        ));
      }
      if (items.length > 1) {
        await repo.sendMediaAlbum(conversationId: cid, items: items);
      } else {
        final it = items.single;
        await repo.sendMediaMessage(
          conversationId: cid,
          mediaType: it.mediaType,
          mediaFile: it.mediaFile,
          thumbnailFile: it.thumbnailFile,
          durationSeconds: it.durationSeconds,
          durationText: it.durationText,
          videoWidth: it.videoWidth,
          videoHeight: it.videoHeight,
        );
      }
    } finally {
      copies.forEach(_dropCopy);
    }
  }
}

/// W8b: "Sent to 3 chats", or the chats that failed by name. [stillSending]:
/// photos and videos are in the chats, but not sent yet.
SendToResult _outcome(
  List<Conversation> chats,
  List<Conversation> failed,
  int missing, {
  int tooLong = 0,
  bool stillSending = false,
}) {
  final names = failed.map((c) => c.displayName).join(', ');
  final sent = chats.length - failed.length;
  var left = missing == 0
      ? ''
      : missing == 1
      ? ' 1 item couldn\'t be loaded and was left out.'
      : ' $missing items couldn\'t be loaded and were left out.';
  if (tooLong > 0) left = ' ${videosLeftOut(tooLong)}$left';
  if (failed.isNotEmpty) {
    return SendToResult(chats, toast: "Couldn't send to $names.$left", error: true);
  }
  final to = sent == 1 ? chats.single.displayName : '$sent chats';
  return SendToResult(
    chats,
    toast: '${stillSending ? 'Sending' : 'Sent'} to $to.$left',
    error: left.isNotEmpty,
  );
}

/// Thrown when nothing picked could be loaded; the picker stays.
class NothingToSend implements Exception {
  const NothingToSend();
}

/// D-6: forwards [messages] to each of [chats], one chat after another, so
/// one failure doesn't stop the rest.
Future<SendToResult> forwardMessages(
  WidgetRef ref,
  List<Message> messages,
  List<Conversation> chats,
) async {
  final (:pieces, :missing) = await _resolve(ref, messages);
  if (pieces.isEmpty) throw const NothingToSend();
  final repo = ref.read(messageRepositoryProvider);
  final failed = <Conversation>[];
  for (final c in chats) {
    try {
      await _sendPieces(repo, c.id, pieces);
    } catch (e) {
      debugPrint('[SendTo] forward to ${c.id} failed: ${e.runtimeType}');
      failed.add(c);
    }
  }
  return _outcome(chats, failed, missing);
}

/// W8b: a share from another app to two or more chats. Photos and videos are
/// in each chat at once at [quality] and shrunk after that (no editor: that
/// stays with one chat); documents and text follow. Throws when the photos
/// and videos can't be sent: nothing went out then.
Future<SendToResult> sendShareToChats(
  WidgetRef ref,
  ReadyShare share,
  List<Conversation> chats, {
  required String quality,
}) async {
  final repo = ref.read(messageRepositoryProvider);
  final visual = [
    for (final f in share.files)
      if (f.kind != SharedKind.document)
        PickedMedia(
          File(f.path),
          f.kind == SharedKind.video ? 'video' : 'image',
        ),
  ];
  final text = share.text?.trim();
  final pieces = [
    for (final f in share.files)
      if (f.kind == SharedKind.document)
        _Piece.media(
          'document',
          LocalMediaFile(file: File(f.path), fileName: p.basename(f.path)),
          null,
          null,
          null,
        ),
    if (text != null && text.isNotEmpty) _Piece.text(text),
  ];
  if (visual.isEmpty && pieces.isEmpty) throw const NothingToSend();

  var refused = const <String>{};
  var tooLong = 0;
  var missing = 0;
  if (visual.isNotEmpty) {
    final sent = await repo.sendPicked(
      conversationIds: [for (final c in chats) c.id],
      items: visual,
      quality: quality,
    );
    refused = sent.refused;
    tooLong = sent.tooBig;
    missing = sent.unreadable;
  }
  final failed = <Conversation>[];
  for (final c in chats) {
    try {
      if (refused.contains(c.id)) throw StateError('refused');
      await _sendPieces(repo, c.id, pieces);
    } catch (e) {
      debugPrint('[SendTo] share to ${c.id} failed: ${e.runtimeType}');
      failed.add(c);
    }
  }
  return _outcome(
    chats,
    failed,
    missing,
    tooLong: tooLong,
    stillSending: visual.isNotEmpty,
  );
}
