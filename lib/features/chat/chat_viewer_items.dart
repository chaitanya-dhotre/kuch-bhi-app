import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/app_strings.dart';
import '../../core/utils/op_id.dart';
import '../../domain/entities/message.dart';
import '../media/screens/media_viewer_screen.dart';
import 'providers/chat_provider.dart';
import 'widgets/media_retry.dart' show mediaHeroTag;

/// Widget sweep D-15: every photo and video in the chat's rows, oldest
/// first, and the index of [openedId]. [newestFirst] is the order
/// `messagesProvider` emits. Same media id rule as `mediaBubbleInputs`.
/// Expired or not-downloaded items stay: each page shows its own state.
({List<MediaViewerItem> items, int index}) chatViewerItems({
  required List<Message> newestFirst,
  required String openedId,
  required String myId,
  required String Function(Message m) nameOf,
  String? openedThumb,
}) {
  final items = <MediaViewerItem>[];
  var index = -1;
  for (final m in newestFirst.reversed) {
    if (m.type != 'image' && m.type != 'video') continue;
    final mine = m.senderId == myId;
    final id = m.serverId ?? (mine && isOpId(m.localId) ? m.localId : null);
    if (id == null) continue;
    if (id == openedId) index = items.length;
    items.add(
      MediaViewerItem(
        serverId: id,
        mediaType: m.type,
        heroTag: mediaHeroTag(id),
        thumbPath: id == openedId ? openedThumb : null,
        senderName: mine ? 'You' : nameOf(m),
        timestamp: m.createdAt,
      ),
    );
  }
  return (items: items, index: index);
}

/// The viewer args a chat bubble opens with: the whole chat's media when its
/// rows are loaded, else just [single] (the old one-page viewer).
MediaViewerArgs chatViewerArgs(WidgetRef ref, MediaViewerArgs opened) {
  // D-10: the chat is right under the viewer, so Reply just closes it.
  final single = MediaViewerArgs(
    conversationId: opened.conversationId,
    serverId: opened.serverId,
    mediaType: opened.mediaType,
    senderName: opened.senderName,
    timestamp: opened.timestamp,
    heroTag: opened.heroTag,
    thumbPath: opened.thumbPath,
    onReply: _closed,
  );
  final cid = single.conversationId;
  final rows = ref.read(messagesProvider(cid)).valueOrNull;
  final myId = ref.read(currentUserIdProvider).valueOrNull;
  if (rows == null || myId == null) return single;
  final conv = ref.read(conversationStreamProvider(cid)).valueOrNull;
  final members = {
    for (final u in ref.read(groupMembersProvider(cid)).valueOrNull ?? const [])
      u.id: u.displayName,
  };
  final fallback = single.mediaType == 'video'
      ? kMediaRowVideoLabel
      : kMediaRowPhotoLabel;
  final r = chatViewerItems(
    newestFirst: rows,
    openedId: single.serverId,
    myId: myId,
    openedThumb: single.thumbPath,
    nameOf: (m) {
      final name = conv?.isGroup == true
          ? members[m.senderId]
          : conv?.otherUser?.displayName;
      return name == null || name.isEmpty ? fallback : name;
    },
  );
  if (r.index < 0 || r.items.length < 2) return single;
  return MediaViewerArgs(
    conversationId: cid,
    serverId: single.serverId,
    mediaType: single.mediaType,
    senderName: single.senderName,
    timestamp: single.timestamp,
    heroTag: single.heroTag,
    thumbPath: single.thumbPath,
    items: r.items,
    initialIndex: r.index,
    onReply: _closed,
  );
}

void _closed() {}
