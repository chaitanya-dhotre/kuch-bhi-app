/// Pure Dart domain entity. No Flutter, no PocketBase, no Drift dependencies.
/// This is what the rest of the app works with.
class User {
  const User({
    required this.id,
    required this.displayName,
    required this.username,
    required this.email,
    required this.friendCode,
    this.avatarUrl,
    this.about,
    this.publicKey,
    this.isOnline = false,
    this.lastSeen,
    required this.createdAt,
    this.groupRole,
    this.deletedAt,
  });

  final String id;
  final String displayName;
  final String username;
  final String email;
  final String friendCode;
  final String? avatarUrl;
  final String? about;
  final String? publicKey;
  final bool isOnline;
  final DateTime? lastSeen;
  final DateTime createdAt;
  final String? groupRole;

  /// Account deletion A6: set when this account was deleted (a tombstone).
  final DateTime? deletedAt;
  bool get isDeleted => deletedAt != null;

  User copyWith({
    String? displayName,
    String? username,
    String? avatarUrl,
    String? about,
    String? publicKey,
    bool? isOnline,
    DateTime? lastSeen,
    String? groupRole,
  }) {
    return User(
      id: id,
      displayName: displayName ?? this.displayName,
      username: username ?? this.username,
      email: email,
      friendCode: friendCode,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      about: about ?? this.about,
      publicKey: publicKey ?? this.publicKey,
      isOnline: isOnline ?? this.isOnline,
      lastSeen: lastSeen ?? this.lastSeen,
      createdAt: createdAt,
      groupRole: groupRole ?? this.groupRole,
      deletedAt: deletedAt,
    );
  }

  Object get _all => (
    (id, displayName, username, email, friendCode, avatarUrl, about),
    (publicKey, isOnline, lastSeen, createdAt, groupRole, deletedAt),
  );

  /// By value, like `Message`.
  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is User && other._all == _all;

  @override
  int get hashCode => _all.hashCode;

  @override
  String toString() => 'User(id: $id, displayName: $displayName, '
      'friendCode: $friendCode, groupRole: $groupRole)';
}
