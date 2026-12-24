import 'user.dart';

class Conversation {
  const Conversation({
    required this.id,
    required this.type,
    this.name,
    this.iconUrl,
    this.lastMessageAt,
    this.isPinned = false,
    this.unreadCount = 0,
    this.otherUser,
    this.onlyAdminsCanMessage = false,
    this.memberCount = 0,
    this.muteUntil,
  });

  final String    id;
  final String    type; // direct | group
  final String?   name;
  final String?   iconUrl;
  final DateTime? lastMessageAt;
  final bool      isPinned;
  final int       unreadCount;
  final User?     otherUser; // populated for direct chats
  final bool      onlyAdminsCanMessage;
  final int       memberCount;
  /// Mute spec D-1: local only; muted while this is in the future.
  final DateTime? muteUntil;

  bool    get isGroup     => type == 'group';
  bool    get isMuted     => muteUntil != null && muteUntil!.isAfter(DateTime.now());

  String  get displayName => isGroup
      ? (name ?? 'Group')
      : (otherUser?.displayName ?? 'Unknown');

  String? get avatarUrl   => isGroup ? iconUrl : otherUser?.avatarUrl;
  bool    get isOnline    => otherUser?.isOnline ?? false;

  Conversation copyWith({
    String? id,
    String? type,
    String? name,
    String? iconUrl,
    DateTime? lastMessageAt,
    bool? isPinned,
    int? unreadCount,
    User? otherUser,
    bool? onlyAdminsCanMessage,
    int? memberCount,
    DateTime? muteUntil,
  }) {
    return Conversation(
      id: id ?? this.id,
      type: type ?? this.type,
      name: name ?? this.name,
      iconUrl: iconUrl ?? this.iconUrl,
      lastMessageAt: lastMessageAt ?? this.lastMessageAt,
      isPinned: isPinned ?? this.isPinned,
      unreadCount: unreadCount ?? this.unreadCount,
      otherUser: otherUser ?? this.otherUser,
      onlyAdminsCanMessage: onlyAdminsCanMessage ?? this.onlyAdminsCanMessage,
      memberCount: memberCount ?? this.memberCount,
      muteUntil: muteUntil ?? this.muteUntil,
    );
  }

  Object get _all => (
    (id, type, name, iconUrl, lastMessageAt, isPinned),
    (unreadCount, otherUser, onlyAdminsCanMessage, memberCount, muteUntil),
  );

  /// By value, like `Message`.
  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is Conversation && other._all == _all;

  @override
  int get hashCode => _all.hashCode;
}
