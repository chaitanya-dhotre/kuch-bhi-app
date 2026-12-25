/// What a chat's notification may show, loosest first
/// (docs/design/pages/notification-text.md §5).
enum NotificationDetail {
  /// Who, which chat, and the message itself.
  message,

  /// Who, which chat, and the kind of message.
  kind,

  /// Only that there is a new message.
  nothing,
}

/// App setting: the choice in Settings, by name.
const kShowInNotifications = 'show_in_notifications';

/// Nothing chosen yet: nobody gets text on their lock screen unasked.
NotificationDetail chosenDetail(String? setting) =>
    NotificationDetail.values.asNameMap()[setting] ?? NotificationDetail.kind;

/// The one place that decides for a chat. The strictest answer counts.
NotificationDetail notificationDetail({
  required NotificationDetail chosen,
  required bool hideNames,
  required bool disappearing,
}) =>
    [
      chosen,
      if (hideNames) NotificationDetail.nothing,
      // Android's own history keeps a text we can't take back.
      if (disappearing) NotificationDetail.kind,
    ].reduce((a, b) => a.index > b.index ? a : b);
