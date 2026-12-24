// Widget sweep W8 C: Message info for your own message — who has read it,
// who has it, who is still waiting, from the server's receipts.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/network/pocketbase_client.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/busy_spinner.dart';
import '../../../core/widgets/section_header.dart';
import '../../../domain/entities/message.dart';
import '../providers/chat_provider.dart';

typedef MessageReceipt = ({
  String recipientId,
  DateTime? deliveredAt,
  DateTime? readAt,
});

/// One message's receipts (by its server id). Not cached: each open is
/// fresh.
final messageReceiptsProvider = FutureProvider.autoDispose
    .family<List<MessageReceipt>, String>((ref, serverId) async {
      final pb = ref.read(pocketbaseClientProvider).pb;
      final rows = await pb
          .collection('message_receipts')
          .getFullList(
            filter: pb.filter('message_id = {:id}', {'id': serverId}),
            fields: 'recipient_id,delivered_at,read_at',
          );
      DateTime? at(String v) => v.isEmpty ? null : DateTime.tryParse(v);
      return [
        for (final r in rows)
          (
            recipientId: r.getStringValue('recipient_id'),
            deliveredAt: at(r.getStringValue('delivered_at')),
            readAt: at(r.getStringValue('read_at')),
          ),
      ];
    });

/// Today "22:04", else "3 Nov, 22:04".
String infoTime(DateTime at, {DateTime? now}) {
  final local = at.toLocal();
  final today = (now ?? DateTime.now()).toLocal();
  final sameDay =
      local.year == today.year &&
      local.month == today.month &&
      local.day == today.day;
  return sameDay
      ? DateFormat('HH:mm').format(local)
      : DateFormat('d MMM, HH:mm').format(local);
}

Future<void> showMessageInfo(BuildContext context, Message message) =>
    showAppSheet<void>(
      context: context,
      useRootNavigator: true,
      builder: (_) => MessageInfoSheet(message: message),
    );

class MessageInfoSheet extends ConsumerWidget {
  const MessageInfoSheet({super.key, required this.message});

  final Message message;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final cid = message.conversationId;
    final conv = ref.watch(conversationStreamProvider(cid)).valueOrNull;
    final isGroup = conv?.isGroup ?? false;
    final myId = message.senderId;
    // Who should get it: the group's members, or the other person.
    final other = conv?.otherUser;
    final names = <String, String>{
      if (isGroup) ...{
        for (final u in ref.watch(groupMembersProvider(cid)).valueOrNull ?? [])
          u.id: u.displayName,
      } else if (other != null)
        other.id: other.displayName,
    }..remove(myId);
    final receipts = ref.watch(messageReceiptsProvider(message.serverId!));

    final Widget body;
    if (receipts.hasError) {
      body = _note(context, "Couldn't load info. Check your connection.");
    } else if (!receipts.hasValue) {
      body = const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: BusySpinner()),
      );
    } else {
      final byId = {for (final r in receipts.value!) r.recipientId: r};
      final read = <(String, DateTime)>[];
      final delivered = <(String, DateTime)>[];
      final waiting = <String>[];
      final ids = {...names.keys, if (isGroup) ...byId.keys}..remove(myId);
      for (final id in ids) {
        final r = byId[id];
        final name = names[id] ?? 'Former member';
        if (r?.readAt != null) {
          read.add((name, r!.readAt!));
        } else if (r?.deliveredAt != null) {
          delivered.add((name, r!.deliveredAt!));
        } else if (names.containsKey(id)) {
          waiting.add(name);
        }
      }
      int newest((String, DateTime) a, (String, DateTime) b) =>
          b.$2.compareTo(a.$2);
      read.sort(newest);
      delivered.sort(newest);
      waiting.sort();
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (read.isNotEmpty) ...[
            SectionHeader('Read by', count: isGroup ? read.length : null),
            for (final (n, at) in read) _row(context, n, 'Read', at),
          ],
          if (delivered.isNotEmpty) ...[
            SectionHeader(
              'Delivered to',
              count: isGroup ? delivered.length : null,
            ),
            for (final (n, at) in delivered) _row(context, n, 'Delivered', at),
          ],
          if (waiting.isNotEmpty) ...[
            SectionHeader('Not delivered yet', count: isGroup ? waiting.length : null),
            for (final n in waiting) _row(context, n, null, null),
          ],
          if (read.isEmpty && delivered.isEmpty && waiting.isEmpty)
            _note(context, 'Not delivered yet.'),
        ],
      );
    }

    return AppSheetChrome(
      title: 'Message info',
      body: SingleChildScrollView(
        key: const Key('message-info'),
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'Sent ${infoTime(message.createdAt)}',
                style: TextStyle(fontSize: AppType.footnote, color: t.inkSoft),
              ),
            ),
            body,
          ],
        ),
      ),
    );
  }

  Widget _note(BuildContext context, String text) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
    child: Semantics(
      liveRegion: true,
      child: Text(
        text,
        style: TextStyle(fontSize: AppType.subheadline, color: context.t.inkSoft),
      ),
    ),
  );

  Widget _row(BuildContext context, String name, String? verb, DateTime? at) {
    final t = context.t;
    final time = at == null ? null : infoTime(at);
    return MergeSemantics(
      child: Semantics(
        label: time == null ? name : '$name, ${verb!.toLowerCase()} $time',
        excludeSemantics: true,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: [
                AppAvatar(initials: initialsOf(name), radius: 18),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: AppType.body, color: t.ink),
                  ),
                ),
                if (time != null) ...[
                  const SizedBox(width: 12),
                  Text(
                    time,
                    style: TextStyle(fontSize: AppType.footnote, color: t.inkSoft),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
