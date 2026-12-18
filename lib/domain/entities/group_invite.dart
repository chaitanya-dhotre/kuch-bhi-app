import 'user.dart';

/// A group invite row from the PB `group_invites` collection.
class GroupInvite {
  const GroupInvite({
    required this.id,
    required this.conversationId,
    required this.conversationName,
    required this.invitedBy,
    required this.status,
    required this.createdAt,
    this.offer,
    this.offerExpires,
    this.memberNames = const [],
  });

  final String id;
  final String conversationId;
  final String conversationName;

  /// User who sent the invite.
  final User invitedBy;

  /// 'pending' | 'accepted' | 'declined'
  final String status;
  final DateTime createdAt;

  /// Signal P5 (§9): the admin's signed offer as written in
  /// `group_invites.offer`, null for an invite from a build before P5.
  final String? offer;

  /// When the offer expires (7 days after it was made).
  final DateTime? offerExpires;

  /// Members of the group as its chain lists them (names this phone knows).
  final List<String> memberNames;

  bool get isPending => status == 'pending';
}

/// An invite as seen from the ADMIN side (group settings): the invitee,
/// not the inviter, is the interesting party.
class PendingGroupInvite {
  const PendingGroupInvite({
    required this.inviteId,
    required this.user,
    required this.status,
  });
  final String inviteId;
  final User   user;
  final String status; // pending | accepted | declined
}
