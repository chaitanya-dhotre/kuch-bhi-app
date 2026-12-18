/// Copy strings the app shows in more than one place (dead-code audit §3).
/// One row per string: import the const, never re-type the text. Everything
/// here is user-visible — a change to a value is a copy change, not a
/// refactor.
library;

// ── Offline strip (I1) — one strip, two scopes. General pages stay
//    contact/search-only; the surfaces that can queue a send promise that
//    the queue flushes on reconnect.
const kOfflineActionsCopy =
    "You're offline — actions are available when you're back.";
const kOfflineSendCopy =
    "You're offline — messages will send when you're back.";

// ── Plain media row labels (§3.5): the icon rows in starred/media lists,
//    bubble retry banners and reply previews.
const kMediaRowPhotoLabel = 'Photo';
const kMediaRowVideoLabel = 'Video';
const kMediaRowVoiceLabel = 'Voice message';
const kMediaRowDocumentLabel = 'Document';

// ── Emoji glyph labels (§3.5): per-type preview glyphs. The one type→label
//    mapping lives in `conversationPreviewLabel` (C9, message_body_text.dart);
//    these are its strings, quoted so the reply quote, pinned banner and the
//    repo's reply-preview builder don't re-type them.
const kPreviewPhotoLabel = '📷 Photo';
const kPreviewVideoLabel = '🎬 Video';
const kPreviewVoiceLabel = '🎤 Voice message';
const kPreviewDocumentLabel = '📎 Document';
const kPreviewStickerLabel = '🍊 Sticker';

/// Message types sent through the text outbox (`text_send`): a sticker is a
/// text whose body names it (mascot §J2.4). Text-only checks (Copy, links,
/// emoji-only, body prefetch) stay on `'text'` on purpose.
const kTextLikeTypes = {'text', 'sticker'};

// ── Failure copy (§3.7) — toasts and empty-state subtitles.
const kUpdateFailedCopy = "Couldn't update. Try again.";
const kSaveFailedCopy = "Couldn't save. Try again.";
const kLoadFriendsFailedCopy = "Couldn't load friends.";
const kConnectionRetryCopy = 'Check your connection and try again.';

// ── Quoted voice row (§3.8): the row body is a typed `m:ss` duration.
String voiceMessageRowCopy(String dur) => 'Voice message · $dur';

// ── Group admin (§3.9): the moderation toast and the mirrored system
//    message body must stay one string.
String adminPromotedCopy(String name) => '$name is now an admin';
String adminDemotedCopy(String name) => '$name is no longer an admin';

/// K3 (mascot spec §G3): the card after a remove; the remove already rotated
/// the group key.
String groupKeyRotatedCopy(String name) =>
    "New group key made. $name can't read new messages.";

// ── Shared buttons / empty states (§3.11).
const kAddFriendCtaLabel = 'Add a Friend';
const kNoPendingRequestsCopy = 'No pending requests';
const kSystemDefaultLabel = 'System default';

// ── Signal P1 (signal-protocol.md §3 "What the user sees"): one line per
//    decrypt reason. A non-technical tester reads these before release.
String waitingForMessageCopy(String sender) =>
    'Waiting for this message. It will appear when $sender opens the app';
const kUpdateToReadCopy = 'Update kuch bhi to read this message';
String heldUnverifiedCopy(int n) => n == 1
    ? '1 message waiting, verify to read'
    : '$n messages waiting, verify to read';
String untrustedIdentityCopy(String sender) =>
    "$sender's security code changed. Verify to read";
const kContentKeyLostCopy = "This message can't be opened on this phone";
const kCouldNotCheckCopy = "This message couldn't be checked";

/// The bubble line for a `decrypt_reason`, or null for none. [sender] is
/// the sender's display name.
String? decryptReasonText(String? reason, String sender) {
  final who = sender.trim().isEmpty ? 'they' : sender.trim();
  return switch (reason) {
    null => null,
    'no_session' ||
    'invalid_prekey' ||
    'no_sender_key' ||
    'chain_behind' ||
    'no_legacy_key' => waitingForMessageCopy(who),
    'scheme_too_new' => kUpdateToReadCopy,
    'held_unverified' => heldUnverifiedCopy(1),
    'untrusted_identity' => untrustedIdentityCopy(who),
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
    'Ask Chaitanya to confirm your new recovery key. Until then, moving to a '
    'new phone needs him too.';
const kAskOperatorNewKey = 'Ask Chaitanya to unlock your new key';

/// Signal P4 §4: the operator notice with the 12 digits to read out.
String operatorNoticeText(String notice, String? digits) =>
    digits == null ? notice : '$notice. Read him this code: $digits';
/// Signal P4 §3: an out-of-date phone (or a new one) restores with the key.
const kRestoreWithRecoveryKey =
    "This phone's key was replaced on another phone. Tap to restore with "
    'your recovery key';
const kOwnKeyMismatch =
    "Your key on the server doesn't match this phone. Ask Chaitanya to "
    'unlock it';
const kOwnPrekeysTampered =
    'Someone with your login changed your keys. Change your password, or '
    "your Google account's password.";

// ── Signal P1 update screen (§10 "The gate comes first").
const kUpdateRequiredTitle = 'Update kuch bhi to keep chatting';
const kUpdateRequiredButton = 'Get the update';
const kUpdateUrl = 'https://kuchbhi.app/';

// ── Signal P3 history backup (§10 "The recovery-key prompt", §7).
const kHistoryBackupPaused = 'History backup is paused. Tap to turn it on.';
const kHistoryPromptTitle = 'Turn on history backup';
const kHistoryPromptBody =
    'Type your recovery key to turn on history backup. It keeps a sealed '
    'copy of your message keys, so a new phone can read your chats.';
const kHistoryPromptLater = 'Later';
const kNoRecoveryKeyAction = "I don't have my recovery key";
const kCurrentKeyTitle = 'Type your current recovery key';
const kCurrentKeyBody =
    'Your new key replaces this one. Type it to show it\'s you.';
const kNoCurrentKeyAction = "I don't have my current key";
const kHistoryBackupRow = 'History backup';
const kHistoryBackupOffNote =
    "Off means your copy only. Friends' backups still hold their side of "
    'your chats.';
const kHistoryBackupOffTitle = 'Turn off history backup?';
const kHistoryBackupOffBody =
    'This deletes your history backup from the server. A new phone will '
    "only get your messages from your friends' side.";
const kUnopenableBackupTitle = "Delete a backup this key can't open?";
const kUnopenableBackupBody =
    "Your server holds a history backup this recovery key can't open. It "
    "wasn't made with your current key. Delete it?";

// ── Signal P5: the signed chain (§9) ──

/// Composer of a group without its first step, after the P5 raise.
const kWaitingForAdminUpdate = 'Waiting for an admin to update';

/// A fork: two valid steps at one seq (decision D6).
const kChainForkNotice =
    "This group's member list was changed in two different ways. Ask an admin to make a new group.";

/// A `create` that doesn't check: sending pauses.
const kChainUncheckedNotice = "This group's member list couldn't be checked";

/// Group info: a pending signed offer.
const kInvitedLabel = 'Invited';

/// Group info: an offer past its 7 days.
const kInviteExpiredLabel = 'Invite expired';

/// The invitee's accept failed its checks.
const kInviteNoLongerValid = 'Invite no longer valid';

/// Group info: a member with an unverified forced key change (D-7b).
const kSuspendedLabel = 'Suspended';
const kReaddAfterCheck = 'Re-add after checking in person';

/// Group info: witness and no-step warnings (§9), naming the person.
String chainWarningText(String name, String kind) => switch (kind) {
  'witness_key' => "$name's key in this group's member list differs from the one you have. They get no keys from you until you check it in person.",
  'no_step' => "$name is in this group's member list without a signed step. They get no keys from you.",
  _ => "$name's place in this group couldn't be checked.",
};
