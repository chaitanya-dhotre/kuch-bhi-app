/// Copy strings the app shows in more than one place (dead-code audit §3).
/// One row per string: import the const, never re-type the text. Everything
/// here is user-visible — a change to a value is a copy change, not a
/// refactor.
library;

import 'app_constants.dart';

// ── Offline strip (I1) — one strip, two scopes. General pages stay
//    contact/search-only; the surfaces that can queue a send promise that
//    the queue flushes on reconnect.
const kOfflineActionsCopy =
    "You're offline. You can do this when you're back online.";
const kOfflineSendCopy =
    "You're offline — messages will send when you're back.";

/// C3: offline with nothing waiting to send.
const kOfflineIdleCopy = 'Offline';

/// In place of the last message, for a chat with Hide messages on.
const kMessagesHiddenCopy = 'Messages hidden';

// ── Group lines (C13b).
const kRemovedFromGroupCopy = 'You were removed from this group';

/// A line whose text is lost for good (written by an older build, which kept
/// it in memory only), or not here yet. Never a bare grey bar.
const kUnknownLineCopy = 'Chat updated';

// ── Plain media row labels (§3.5): the icon rows in starred/media lists,
//    bubble retry banners and reply previews.
const kMediaRowPhotoLabel = 'Photo';
const kMediaRowVideoLabel = 'Video';
const kMediaRowVoiceLabel = 'Voice message';
const kMediaRowDocumentLabel = 'Document';

/// Message types sent through the text outbox (`text_send`): a sticker is a
/// text whose body names it (mascot §J2.4). Text-only checks (Copy, links,
/// emoji-only, body prefetch) stay on `'text'` on purpose.
const kTextLikeTypes = {'text', 'sticker'};

// ── Failure copy (§3.7) — toasts and empty-state subtitles.
const kUpdateFailedCopy = "Couldn't update. Try again.";
const kSaveFailedCopy = "Couldn't save. Try again.";
const kLoadFriendsFailedCopy = "Couldn't load friends.";
const kConnectionRetryCopy = 'Check your connection and try again.';

// ── Media the server no longer keeps (round 2 C16).
/// The short label for a tile. [what] is a row label ("Photo").
String mediaGoneCopy(String what) => '$what no longer available';

/// The full sentence, where there is room. It names a number of days only
/// when this item's own dates give a real keep time that has run out.
String mediaGoneWhyCopy(String what, {DateTime? sentAt, DateTime? expiresAt}) {
  const keepTimes = [
    AppConstants.retentionVoiceDays, // voice messages and documents
    AppConstants.retentionPhotoNormalDays,
    AppConstants.retentionPhotoHighDays,
    AppConstants.retentionVideoNormalDays,
    AppConstants.retentionVideoHighDays,
  ];
  final days =
      sentAt == null || expiresAt == null || expiresAt.isAfter(DateTime.now())
      ? null
      : (expiresAt.difference(sentAt).inHours / 24).round();
  return keepTimes.contains(days)
      ? 'This ${what.toLowerCase()} was kept on the server for $days days, '
            "and there's no copy on this phone."
      : '${what}s are only kept on the server for a while, and there\'s no '
            'copy of this one on this phone.';
}

/// Media & docs: how many are left out, and what an emptied tab says.
String mediaGoneCountCopy(int n, String what) => n == 1
    ? '1 ${what.toLowerCase()} is no longer available'
    : '$n ${what.toLowerCase()}s are no longer available';

/// Media this phone can't open; [kCantOpenWhyCopy] says why.
const kMediaCantOpenCopy = "Can't be opened on this phone";

// ── Quoted voice row (§3.8): the row body is a typed `m:ss` duration.
String voiceMessageRowCopy(String dur) => 'Voice message · $dur';

// ── Group admin (§3.9): the moderation toast and the mirrored system
//    message body must stay one string.
String adminPromotedCopy(String name) => '$name is now an admin';
String adminDemotedCopy(String name) => '$name is no longer an admin';

/// K3 (mascot spec §G3): the card after a remove; the remove already rotated
/// the group key.
String groupKeyRotatedCopy(String name) =>
    "$name was removed and can't read new messages here.";

// ── Shared buttons / empty states (§3.11).
const kAddFriendCtaLabel = 'Add a friend';
const kNoPendingRequestsCopy = 'No pending requests';
const kSystemDefaultLabel = 'System default';

// ── Signal P1 (signal-protocol.md §3 "What the user sees"): one line per
//    decrypt reason. A non-technical tester reads these before release.
String waitingForMessageCopy(String sender) => sender.isEmpty
    ? 'Waiting for this message. It will appear when they open the app'
    : 'Waiting for this message. It will appear when $sender opens the app';
const kUpdateToReadCopy = 'Update Kuch Bhi to read this message';

/// Held until the code is checked: a change nobody confirmed, or no
/// confirmed code yet (so it can't say "changed").
String checkCodeToReadCopy(String sender) =>
    "Check ${sender.isEmpty ? 'their' : "$sender's"} security code to read "
    'this message';

/// The one sentence for a message this phone can't open (round 2 C21), with
/// [kCantOpenWhyCopy] behind "Why?".
const kContentKeyLostCopy = "This message can't be opened on this phone";
const kWhyLabel = 'Why?';
const kCantOpenWhyCopy =
    "This phone doesn't have the key that unlocks it. That usually happens "
    'with older messages, after a reinstall or a move to a new phone.';
const kCouldNotCheckCopy =
    "This message failed a safety check, so it isn't shown";

/// A chat whose every message is locked (C8). No admin or friend can help.
const kOlderLockedTitle = "Older messages can't be opened on this phone";
const kOlderLockedBody =
    "This phone doesn't have the key that unlocks them. That usually "
    'happens after a reinstall or a move to a new phone.';

/// The bubble line for a `decrypt_reason`, or null for none. [sender] is
/// the sender's display name.
String? decryptReasonText(String? reason, String sender) {
  final who = sender.trim();
  return switch (reason) {
    null => null,
    'no_session' ||
    'invalid_prekey' ||
    'no_sender_key' ||
    'chain_behind' ||
    'no_legacy_key' => waitingForMessageCopy(who),
    'scheme_too_new' => kUpdateToReadCopy,
    'held_unverified' || 'untrusted_identity' => checkCodeToReadCopy(who),
    'content_key_lost' => kContentKeyLostCopy,
    'bad_payload' ||
    'bad_envelope' ||
    'bad_body' ||
    'below_floor' => kCouldNotCheckCopy,
    _ => null,
  };
}

// ── Signal P4 (§7, §8): the owner's own key.
const kAskOperatorNewRecoveryKey =
    'Ask Chaitanya to approve your new recovery key before you move to a new '
    'phone.';
const kAskOperatorNewKey = 'Ask Chaitanya to approve your fresh start';

/// Signal P4 §4: the operator notice with the 12 digits to read out.
String operatorNoticeText(String notice, String? digits) =>
    digits == null ? notice : '$notice. Read out this code: $digits';

/// Signal P4 §3: an out-of-date phone (or a new one) restores with the key.
const kRestoreWithRecoveryKey =
    'Your account was set up on another phone. To use it here again, tap and '
    'type your recovery key.';
const kOwnKeyMismatch =
    "Something changed on your account that this phone didn't do. Ask "
    'Chaitanya to check it';
const kOwnPrekeysTampered =
    "Someone used your login to change your account's security keys. Change "
    'your password now, or your Google password if you sign in with Google.';

// ── Signal P1 update screen (§10 "The gate comes first").
const kUpdateRequiredTitle = 'Update Kuch Bhi to keep chatting';
const kUpdateRequiredButton = 'Get the update';
const kUpdateUrl = 'https://kuchbhi.app/';

// ── Signal P3 history backup (§10 "The recovery-key prompt", §7).
const kHistoryBackupPaused = 'History backup is paused. Tap to turn it on.';
const kHistoryPromptTitle = 'Turn on history backup';
const kHistoryPromptBody =
    'Type your recovery key to turn on history backup. It lets you open your '
    'old chats on a new phone. Only your recovery key unlocks it.';
const kHistoryPromptLater = 'Later';
const kNoRecoveryKeyAction = "I don't have my recovery key";
const kCurrentKeyTitle = 'Type your current recovery key';
const kCurrentKeyBody =
    'Your new key replaces this one. Type it to show it\'s you.';
const kNoCurrentKeyAction = "I don't have my current key";
const kHistoryBackupRow = 'History backup';
const kHistoryBackupOffNote =
    "Turning this off removes only your copy. Your friends' backups still "
    'include their chats with you.';
const kHistoryBackupOffTitle = 'Turn off history backup?';
const kHistoryBackupOffBody =
    'This deletes your history backup from the server. After a reinstall or '
    "on a new phone, your older messages won't open.";
/// While older messages are still locked here, the backup is their only copy.
const kHistoryBackupOffLockedBody =
    'This deletes your history backup from the server. Your older messages '
    'are still locked on this phone, and they will never open again.';

// ── Sign out (round 2 D7). Never softer than the truth: the wipe deletes the
//    keys, and "old photos" are the ones only this phone still has.
const kSignOutTitle = 'Sign out?';
const kSignOutBody =
    'Your chats leave this phone. To get them back, sign in again and type '
    "your recovery key. Disappearing messages and old photos won't come back.";
const kSignOutNoBackup =
    'Your chats leave this phone. History backup is off, so your messages may '
    'never open again.';
const kSignOutTurnOnFirst = 'To keep them, turn it on first.';
const kSignOutOffline =
    "You're offline, so your newest messages can't be backed up. If you sign "
    "out now, they won't open again.";
const kSignOutEnded =
    "Your newest messages aren't backed up yet. Sign in again first, or they "
    "won't open again.";
String signOutUnsent(int n) => n == 1
    ? "1 message hasn't been sent. It'll be deleted."
    : "$n messages haven't been sent. They'll be deleted.";
const kSigningOut = 'Signing out…';
const kSignOutFailed = "Couldn't sign out. Try again.";
const kSignOutUnsavedTitle = "Your newest messages aren't backed up";
const kSignOutUnsavedBody =
    "Sign out now and they won't open again. Stay signed in to try again "
    'later.';

// ── Signing back in on the same phone (round 2 D7): sign-out deleted the
//    keys, and only the history backup still has them.
const kUnlockHistoryTitle = 'Get your chats back';
const kUnlockHistoryBody =
    'Type your recovery key to open your older messages on this phone.';
/// "Make a new recovery key?" while older messages are still locked here.
const kNewKeyLockedBody =
    'Your old recovery key stops working, and your older messages stay locked '
    'for good. New messages are backed up under the new key.';
const kUnlockHistoryBanner =
    'Your older messages are locked. Tap to type your recovery key.';
const kUnopenableBackupTitle = 'Delete an old history backup?';
const kUnopenableBackupBody =
    "It was made with a different recovery key, so this one can't open it. "
    "Deleting it can't be undone.";

// ── Signal P5: the signed chain (§9) ──

/// Composer of a group without its first step.
const kWaitingForAdminUpdate =
    'You can send messages here once a group admin opens Kuch Bhi';

/// A fork: two valid steps at one seq (decision D6).
const kChainForkNotice =
    'This group has two conflicting member lists, so sending is off: a '
    'message could reach the wrong people. Ask an admin to make a new group.';

/// Group info: a pending signed offer.
const kInvitedLabel = 'Invited';

/// Group info: an offer past its 7 days.
const kInviteExpiredLabel = 'Invite expired';

/// Group info: a member with an unverified forced key change (D-7b). One
/// line in the member row.
const kSuspendedLabel = 'On hold: check their code, then re-add';

/// Group info: witness and no-step warnings (§9), naming the person.
String chainWarningText(String name, String kind) => switch (kind) {
  'witness_key' =>
    "$name's security code in this group isn't the one this phone knows. "
        "$name can't read your messages here until you check the code "
        'together in person or on a video call.',
  'no_step' =>
    '$name is listed as a member, but nothing proves an admin added them. '
        "$name can't read your messages here. Ask an admin about it.",
  _ =>
    "This phone couldn't confirm that $name belongs in this group, so $name "
        "can't read your messages here. Ask an admin about it.",
};

// ── Sending photos and videos (round 2 wave 4: D8 and big videos) ──

/// The two notification types, as Android's settings list them.
const kSendingChannel = 'Sending photos, videos and files';
const kSendFailedChannel = "Couldn't send";

String _items(int n) => n == 1 ? '1 item' : '$n items';

// The notifications never say which chat or show the picture.
String sendingTitle(int n) => 'Sending ${_items(n)}';
const kSendingOfflineTitle = 'Waiting for internet';
String sendingOfflineText(int n) => '${_items(n)} still to send';
const kSendingLaterTitle = 'Not sent yet';
String sendingLaterText(int n) => 'Open Kuch Bhi to finish sending ${_items(n)}.';
String sendFailedTitle(int n) => "Couldn't send ${_items(n)}";
const kSendFailedText = 'Open the chat to try again.';

/// [missing] bytes, said in whole tens of MB, rounded up.
String noSpaceText(int missing) {
  final mb = (missing / (10 * 1024 * 1024)).ceil() * 10;
  return 'Not enough free space on this phone. Free up about $mb MB and try '
      'again.';
}

/// [longest] = "8:10", the longest video that can be sent.
String videoTooLong(String longest) =>
    'Too long to send. Trim it to $longest or shorter.';
String videosLeftOut(int n) => n == 1
    ? '1 video is too long to send and was left out.'
    : '$n videos are too long to send and were left out.';

/// Quality sheet: [length] = "1:20".
String highOnlyUpTo(String length) => 'Only for videos up to $length.';
String longVideosLessSharp(String length) =>
    'Videos longer than $length are less sharp.';
