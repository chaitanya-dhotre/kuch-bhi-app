import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/tokens.dart';
import '../../../data/local/database/app_database.dart';
import '../../../data/local/database/tables/app_settings_table.dart';

/// How one chat looks on this phone (spec docs/design/pages/chat-capybara.md).
/// Nothing here goes to the server.

const _kLook = 'chat_look.';
const _kCapy = 'capy_in_chats';

enum ChatColour {
  marigold('Marigold', WarmPopTokens.primary100, WarmPopTokens.primary900),
  rose('Rose', WarmPopTokens.chatRose, WarmPopTokens.chatRoseDark),
  leaf('Leaf', WarmPopTokens.chatLeaf, WarmPopTokens.chatLeafDark),
  water('Water', WarmPopTokens.chatWater, WarmPopTokens.chatWaterDark),
  sky('Sky', WarmPopTokens.chatSky, WarmPopTokens.chatSkyDark);

  const ChatColour(this.label, this.light, this.dark);
  final String label;
  final Color light, dark;

  Color of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? dark : light;
}

typedef ChatLook = ({
  /// Time and ticks on every message.
  bool times,

  /// The messages can't be read until one is held.
  bool hidden,
  ChatColour colour,
});

/// All chats at once: Home keeps it loaded, so a chat knows its look on its
/// first frame.
final _looksProvider = StreamProvider<Map<String, String>>(
  (ref) =>
      ref.watch(appDatabaseProvider).settingsDao.watchPrefix(_kLook),
);

/// Null until it is known. Show no message text before that: showing first and
/// hiding later would give away what should be hidden.
final chatLookProvider = Provider.family<ChatLook?, String>((ref, chatId) {
  final all = ref.watch(_looksProvider).valueOrNull;
  if (all == null) return null;
  return (
    times: all['${_kLook}times.$chatId'] == 'true',
    hidden: all['${_kLook}hidden.$chatId'] == 'true',
    colour:
        ChatColour.values.asNameMap()[all['${_kLook}colour.$chatId']] ??
        ChatColour.marigold,
  );
});

/// The capybara in the chats: it moves, it only changes its picture, or a
/// plain button takes its place.
enum CapyInChats { moves, still, off }

final capyInChatsProvider = StreamProvider<CapyInChats>(
  (ref) => _watch(ref, _kCapy)
      .map((v) => CapyInChats.values.asNameMap()[v] ?? CapyInChats.moves),
);

/// Off works both ways: not sent, and not shown.
final showTypingProvider = StreamProvider<bool>(
  (ref) => _watch(ref, AppSettingsKeys.showTyping).map((v) => v != 'false'),
);

final chatLookControllerProvider =
    Provider((ref) => ChatLookController(ref.watch(appDatabaseProvider)));

class ChatLookController {
  ChatLookController(this._db);
  final AppDatabase _db;

  Future<void> setTimes(String chatId, bool on) =>
      _db.settingsDao.setSetting('${_kLook}times.$chatId', '$on');
  Future<void> setHidden(String chatId, bool on) =>
      _db.settingsDao.setSetting('${_kLook}hidden.$chatId', '$on');
  Future<void> setColour(String chatId, ChatColour c) =>
      _db.settingsDao.setSetting('${_kLook}colour.$chatId', c.name);
  Future<void> setCapy(CapyInChats v) =>
      _db.settingsDao.setSetting(_kCapy, v.name);
  Future<void> setShowTyping(bool on) =>
      _db.settingsDao.setSetting(AppSettingsKeys.showTyping, '$on');
}

Stream<String?> _watch(Ref ref, String key) =>
    ref.watch(appDatabaseProvider).settingsDao.watchSetting(key);
