import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:go_router/go_router.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/constants/app_constants.dart';
import '../core/router/app_router.dart';
import '../core/utils/serial_per_key.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/tables/app_settings_table.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import '../domain/entities/conversation.dart';
import '../domain/repositories/message_repository.dart';
import '../features/chat/chat_run_grouping.dart' show albumTypesLabel;
import '../features/chat/widgets/message_body_text.dart'
    show conversationPreviewLabel;
import '../infrastructure/ingest/ingest_batch.dart';
import '../infrastructure/ingest/ingest_boundary.dart';
import 'message_peek.dart';
import 'notification_detail.dart';

/// A message a push announced: what its chat's notification keeps of it.
typedef PushedMessage = ({String id, String senderId, String name});

/// One line of a chat's notification. [text] is the app's own word for the
/// kind, or the message itself when [own] is true.
typedef NotificationLine = ({
  PushedMessage from,
  String text,
  DateTime? at,
  bool own,
});

class FcmService {
  FcmService._();

  static final _localNotifications = FlutterLocalNotificationsPlugin();

  // Notification channels (per bible §9).
  static const _msgChannelId     = 'kb_messages';
  static const _msgChannelName   = 'Messages';
  static const _reqChannelId     = 'kb_requests';
  static const _reqChannelName   = 'Friend Requests';
  static const _sysChannelId     = 'kb_system';
  static const _sysChannelName   = 'System';

  static AppDatabase? _db;
  static SecureStorageService? _storage;
  static MessageRepository? _repository;

  static String? activeConversationId;
  static bool _notificationsReady = false;

  /// One-shot guard: at most one cold-start launch tap routes per app
  /// process. A launch reachable via both getInitialMessage (FCM) and
  /// the local-notification launch details must never double-push.
  static bool _launchHandled = false;

  static void setRepository(MessageRepository repo) {
    _repository = repo;
  }

  @visibleForTesting
  static void setStoresForTest(AppDatabase? db, SecureStorageService? storage) {
    _db = db;
    _storage = storage;
  }

  /// Initializes local notifications + all channels. Idempotent and safe to
  /// call from the background isolate (which does NOT run [init]).
  static Future<void> _ensureNotifications() async {
    if (_notificationsReady) return;
    await _localNotifications.initialize(
      const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_notification'),
      ),
      // Tap routing — this response channel fires ONLY while the app is
      // running (foreground or background-alive). A tap that cold-starts
      // a killed app never reaches it on v18; those launches are recovered
      // after initialize() via getNotificationAppLaunchDetails — see
      // _handleLocalLaunchDetails below.
      onDidReceiveNotificationResponse: _onNotificationResponse,
    );
    final android = _localNotifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    await android?.createNotificationChannel(const AndroidNotificationChannel(
      _msgChannelId, _msgChannelName, importance: Importance.high));
    await android?.createNotificationChannel(const AndroidNotificationChannel(
      _reqChannelId, _reqChannelName, importance: Importance.defaultImportance));
    await android?.createNotificationChannel(const AndroidNotificationChannel(
      _sysChannelId, _sysChannelName, importance: Importance.low));
    _notificationsReady = true;
  }

  // ── Init (call once at app start) ─────────────────────────────

  static Future<void> init(AppDatabase db, SecureStorageService storage) async {
    _db = db;
    _storage = storage;

    // Request permission.
    final messaging = FirebaseMessaging.instance;
    await messaging.requestPermission(
      alert: true, badge: true, sound: true,
    );

    // Init local notifications + channels.
    await _ensureNotifications();

    // Foreground messages: show notification + mark delivered.
    FirebaseMessaging.onMessage.listen(_handleForegroundMessage);

    // Tap on an FCM-displayed notification while the app is in the
    // background (system tray) — route by message data.
    FirebaseMessaging.onMessageOpenedApp.listen(
      (msg) => _routeFromData(msg.data),
    );

    // Cold start from an FCM-displayed notification tap. Fire-and-forget:
    // this runs in main() before runApp(), and auth/sync still resolve on
    // splash, so the routing helper polls until the router is ready.
    unawaited(_handleInitialMessage());

    // Cold start from a LOCAL-notification tap (app was killed): v18's
    // response channel never fires for that, so recover the launch payload
    // from the plugin now that initialize() has run, and route it through
    // the same payload path (same router-ready wait guard inside).
    unawaited(_handleLocalLaunchDetails());

    // Token refresh listener
    FirebaseMessaging.instance.onTokenRefresh.listen((newToken) async {
      debugPrint('[FCM] Token refreshed.');
      try {
        final localDb = _db ?? AppDatabase();
        final userId = await localDb.settingsDao.getSetting(AppSettingsKeys.currentUserId);
        if (userId != null && userId.isNotEmpty) {
          final localStorage = _storage ?? SecureStorageService();
          String? token = await localStorage.getAuthToken();
          if (token != null && token.isNotEmpty) {
            final pb = PocketBase(AppConstants.baseUrl);
            pb.authStore.save(token, null);
            await pb.collection('users').update(userId, body: {'fcm_token': newToken});
            await localDb.settingsDao.setSetting('last_fcm_token', newToken);
          }
        }
        if (_db == null) {
          await localDb.close();
        }
      } catch (e) {
        debugPrint('[FCM] Token refresh update failed: $e');
      }
    });

    // Register the token, retrying with backoff. On microG / degraded
    // Play-services devices the first getToken() often fails with
    // "Firebase Installations Service is unavailable" — a later retry
    // usually succeeds once microG finishes its own registration.
    unawaited(_registerTokenWithRetry());
  }

  static Future<void> _registerTokenWithRetry() async {
    const delays = [0, 15, 60, 300, 900]; // seconds
    for (final delay in delays) {
      if (delay > 0) await Future.delayed(Duration(seconds: delay));
      try {
        final localDb = _db ?? AppDatabase();
        final userId = await localDb.settingsDao
            .getSetting(AppSettingsKeys.currentUserId);
        if (userId == null || userId.isEmpty) {
          if (_db == null) await localDb.close();
          continue; // not logged in yet — try again later
        }
        final fcmToken = await FirebaseMessaging.instance.getToken();
        if (fcmToken == null || fcmToken.isEmpty) {
          if (_db == null) await localDb.close();
          continue;
        }
        final localStorage = _storage ?? SecureStorageService();
        String? token = await localStorage.getAuthToken();
        if (token != null && token.isNotEmpty) {
          final pb = PocketBase(AppConstants.baseUrl);
          pb.authStore.save(token, null);
          await pb.collection('users').update(userId, body: {'fcm_token': fcmToken});
          await localDb.settingsDao.setSetting('last_fcm_token', fcmToken);
          debugPrint('[FCM] Token registered successfully.');
          if (_db == null) await localDb.close();
          return; // success
        }
        if (_db == null) await localDb.close();
      } catch (e) {
        debugPrint('[FCM] token registration attempt failed: $e');
      }
    }
    debugPrint('[FCM] Token registration gave up — device likely has no '
        'working push services. Realtime SSE remains the delivery path.');
  }

  // ── Notification tap routing ────────────────────────────────────
  //
  // Payload map (local notifications shown by this service):
  //   'friend_requests'    -> FriendRequestsScreen
  //   'chat:<conv_id>'     -> ChatScreen for that conversation
  // FCM data types (onMessageOpenedApp / getInitialMessage):
  //   'friend_request' / 'group_invite' -> FriendRequestsScreen
  //   'new_message' (conversation_id)   -> ChatScreen for that conversation
  // Anything else is a logged no-op. Every path is crash-proofed: a bad
  // payload never takes the app down, it just opens/keeps the current state.

  /// flutter_local_notifications tap callback (main isolate only — the
  /// background isolate's registration of this simply never fires there).
  /// On v18 this response channel fires ONLY while the app is running
  /// (foreground or background-alive); a tap that cold-starts a killed
  /// app never reaches it. Cold-start local-notification taps are
  /// recovered by [_handleLocalLaunchDetails] via
  /// getNotificationAppLaunchDetails after initialize().
  static Future<void> _onNotificationResponse(
    NotificationResponse response,
  ) async {
    await _routeFromPayload(response.payload);
  }

  /// Cold-start tap on an FCM-displayed notification.
  static Future<void> _handleInitialMessage() async {
    if (_launchHandled) return; // local-notification path already routed.
    try {
      final msg = await FirebaseMessaging.instance.getInitialMessage();
      if (msg == null || _launchHandled) return;
      _launchHandled = true;
      await _routeFromData(msg.data);
    } catch (e) {
      debugPrint('[FCM] getInitialMessage failed: $e');
    }
  }

  /// Cold-start tap on a LOCAL notification shown by this service (app was
  /// killed). On v18 the plugin's response channel only fires while the app
  /// is running, so this launch never invokes
  /// [onDidReceiveNotificationResponse] — instead recover the launch
  /// payload via getNotificationAppLaunchDetails and route it through the
  /// same [_routeFromPayload] path the response handler uses. Best-effort:
  /// any failure is a no-op, and a normal launcher-icon open reports
  /// didNotificationLaunchApp=false, so it never re-routes an old
  /// notification.
  static Future<void> _handleLocalLaunchDetails() async {
    if (_launchHandled) return; // FCM getInitialMessage already routed.
    try {
      final details =
          await _localNotifications.getNotificationAppLaunchDetails();
      if (details == null || !details.didNotificationLaunchApp) return;
      if (_launchHandled) return; // FCM path won the concurrent race.
      _launchHandled = true;
      await _routeFromPayload(details.notificationResponse?.payload);
    } catch (e) {
      // Silent no-op — cold-start recovery must never break app start.
      debugPrint('[FCM] Local notification launch recovery failed: $e');
    }
  }

  static Future<void> _routeFromPayload(String? payload) async {
    try {
      if (payload == null || payload.isEmpty) return;
      if (payload == 'friend_requests') {
        await _pushFriendRequests();
        return;
      }
      if (payload.startsWith('chat:')) {
        final convId = payload.substring('chat:'.length);
        if (convId.isNotEmpty) await _openChat(convId);
        return;
      }
      debugPrint('[FCM] Tap with unknown payload "$payload" — no-op.');
    } catch (e, s) {
      debugPrint('[FCM] Tap routing failed: $e\n$s');
    }
  }

  static Future<void> _routeFromData(Map<String, dynamic> data) async {
    try {
      final type = data['type'] as String?;
      if (type == 'friend_request' || type == 'group_invite') {
        await _pushFriendRequests();
        return;
      }
      if (type == 'new_message') {
        final convId = data['conversation_id'] as String?;
        if (convId != null && convId.isNotEmpty) await _openChat(convId);
        return;
      }
      debugPrint('[FCM] Tap with unknown type "$type" — no-op.');
    } catch (e, s) {
      debugPrint('[FCM] Tap routing failed: $e\n$s');
    }
  }

  static Future<void> _pushFriendRequests() async {
    if (!await _waitForRouter()) return;
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    if (_currentLocation() == AppRoutes.friendRequests) return; // already there
    ctx.push(AppRoutes.friendRequests);
  }

  static Future<void> _openChat(String conversationId) async {
    if (!await _waitForRouter()) return;
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;

    // Already viewing this chat — don't stack a duplicate route.
    if (_currentLocation() == AppRoutes.chat) {
      final top = GoRouter.of(ctx).state.extra;
      if (top is Conversation && top.id == conversationId) return;
    }

    final conv = await _loadConversation(conversationId);
    if (conv == null) {
      debugPrint('[FCM] Conversation $conversationId not cached locally — '
          'staying on current screen. (Follow-up: fetch conversation from '
          'server on tap when local cache is cold.)');
      return;
    }
    // Re-check after the async conversation lookup: mounted, and still
    // not already viewing this chat. N taps that raced past the check
    // above resume here one at a time — the first pushes, the rest see
    // the target chat already on top and bail instead of stacking.
    if (!ctx.mounted) return;
    if (_currentLocation() == AppRoutes.chat) {
      final top = GoRouter.of(ctx).state.extra;
      if (top is Conversation && top.id == conversationId) return;
    }
    ctx.push(AppRoutes.chat, extra: conv);
  }

  /// Resolves the [Conversation] for a tap. Prefers the repository (fills
  /// otherUser / memberCount via the same mapping the home list uses);
  /// falls back to the raw Drift row for cold starts where the repository
  /// provider has not been built yet. Best-effort — null means "don't
  /// navigate", never a crash.
  static Future<Conversation?> _loadConversation(String conversationId) async {
    final repo = _repository;
    if (repo != null) {
      try {
        final conv = await repo.watchConversation(conversationId).first;
        if (conv != null) return conv;
      } catch (e) {
        debugPrint('[FCM] watchConversation tap lookup failed: $e');
      }
    }
    final db = _db;
    if (db != null) {
      try {
        final row =
            await db.conversationsDao.getConversationById(conversationId);
        if (row != null) {
          return Conversation(
            id:        row.id,
            type:      row.type,
            name:      row.name,
            iconUrl:   row.iconUrl,
            lastMessageAt:      row.lastMessageAt,
            onlyAdminsCanMessage: row.onlyAdminsCanMessage,
          );
        }
      } catch (e) {
        debugPrint('[FCM] DAO tap lookup failed: $e');
      }
    }
    return null;
  }

  /// Current top route location, or null if the router isn't usable yet.
  static String? _currentLocation() {
    final ctx = rootNavigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return null;
    try {
      return GoRouter.of(ctx).state.matchedLocation;
    } catch (_) {
      return null; // InheritedGoRouter not mounted yet — caller retries.
    }
  }

  /// Early taps (cold start / launch from a killed app) can arrive before
  /// runApp() has mounted the router, and auth + encryption-sync keep the
  /// app on splash for a few seconds after. Poll until the router leaves
  /// splash, then give up best-effort — never fight the redirect logic.
  static Future<bool> _waitForRouter() async {
    for (var i = 0; i < 15; i++) {
      final loc = _currentLocation();
      if (loc != null && loc != AppRoutes.splash) return true;
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    debugPrint('[FCM] Router never left splash — giving up on tap routing.');
    return false;
  }

  // ── Foreground handler ─────────────────────────────────────────

  /// Whether an account is signed in here. Sign-out no longer waits for the
  /// push token's clean-up (D7), so a push for the old account can still
  /// come in; it must not show a friend's name on a signed-out phone.
  @visibleForTesting
  static Future<bool> isSignedIn(AppDatabase db) async =>
      (await db.settingsDao.getSetting(AppSettingsKeys.currentUserId) ?? '')
          .isNotEmpty;

  /// A failed read counts as signed in: never lose a notification.
  static Future<bool> _signedIn() async {
    AppDatabase? localDb;
    try {
      localDb = _db ?? AppDatabase();
      return await isSignedIn(localDb);
    } catch (e) {
      debugPrint('[FCM] signed-in check failed: $e');
      return true;
    } finally {
      if (_db == null && localDb != null) await localDb.close();
    }
  }

  static Future<void> _handleForegroundMessage(RemoteMessage msg) async {
    if (!await _signedIn()) return;
    await _handle(msg.data, (messageId, conversationId) async {
      final repo = _repository;
      if (repo == null) return _cacheMessageBackground(messageId, conversationId);
      // Cached at once, so the chat has it when it opens. A deleted message
      // is cached as deleted.
      await repo.fetchAndCacheSingleMessage(messageId, conversationId);
      return false;
    });
  }

  // ── Background handler (called from main.dart) ─────────────────

  static Future<void> handleBackgroundMessage(RemoteMessage msg) async {
    if (!await _signedIn()) return;
    // One read of the protected storage for the whole push: each one costs a
    // quarter of a second on the Redmi, however small. A new one per push:
    // this part of the app can live for days.
    try {
      _storage = await SecureStorageService.snapshot();
    } catch (e) {
      _storage = null; // each read tries for itself
      debugPrint('[FCM] storage snapshot failed: ${e.runtimeType}');
    }
    // The background isolate has NOT run init() — set up notifications first,
    // otherwise the channel doesn't exist and nothing is shown.
    await _ensureNotifications();
    // Pre-cache the message so it's already in Drift when the user opens the
    // app from the notification (fixes "notification arrives but no message").
    await _handle(msg.data, _cacheMessageBackground)
        .whenComplete(() => _storage = null);
  }

  /// A type this build doesn't know is a newer server's: nothing to do.
  static Future<void> _handle(
    Map<String, dynamic> data,
    Future<bool> Function(String messageId, String conversationId) fetch,
  ) =>
      switch (data['type']) {
        'new_message' => handleNewMessage(data, fetch),
        'message_deleted' => handleDeletedPush(data),
        'friend_request' || 'group_invite' => showRequest(data),
        _ => Future.value(),
      };

  /// How long a notification waits to learn the message's kind, and its text
  /// where that may show. After that it says "New message" and is corrected
  /// without a sound.
  static const kindWait = Duration(seconds: 3);

  /// How long one push may hold up the next: Android hands them over one at a
  /// time, and the server's client has no time limit of its own.
  static const _restWait = Duration(seconds: 10);

  /// Fetch, show, then mark delivered: the friend sees it before the sender's
  /// tick does. [fetch] caches the message and is true when it was already
  /// deleted for everyone.
  @visibleForTesting
  static Future<void> handleNewMessage(
    Map<String, dynamic> data,
    Future<bool> Function(String messageId, String conversationId) fetch,
  ) async {
    final messageId      = data['message_id'] as String?;
    final conversationId = data['conversation_id'] as String?;
    if (messageId == null || conversationId == null) return;

    var late = false;
    final fetching = () async {
      var deleted = false;
      try {
        deleted = await fetch(messageId, conversationId);
      } catch (e) {
        debugPrint('[FCM] fetch failed: $e');
      }
      return (deleted: deleted, text: deleted ? null : await _text(messageId));
    }();
    final (:deleted, :text) = await fetching.timeout(kindWait, onTimeout: () {
      late = true;
      return (deleted: false, text: null);
    });
    // Mute spec D-1: the fetch and the delivered mark still run, so the
    // sender's ticks never reveal a mute; only the notification is skipped.
    final muted = await _isMuted(conversationId);
    if (!deleted && !muted) {
      await _updateChatNotification(
        conversationId,
        add: (
          id: messageId,
          senderId: data['sender_id'] as String? ?? '',
          name: _senderName(data),
        ),
        texts: {messageId: ?text},
      );
    }
    await Future.wait([
      _markDelivered(messageId, conversationId),
      if (late)
        fetching.then((r) => _updateChatNotification(
              conversationId,
              remove: r.deleted ? messageId : null,
              texts: {messageId: ?r.text},
            )),
    ]).timeout(_restWait, onTimeout: () => const []);
  }

  /// The message itself, when its chat's notification may show it. Null says
  /// the kind, as for anything that can't be opened here.
  static Future<String?> _text(String messageId) async {
    AppDatabase? localDb;
    try {
      localDb = _db ?? AppDatabase();
      final row = await localDb.messagesDao.getMessageByServerId(messageId);
      if (row == null || row.type != 'text') return null;
      final chat = await localDb.conversationsDao
          .getConversationById(row.conversationId);
      if (row.conversationId == activeConversationId ||
          isMutedAt(chat?.muteUntil, DateTime.now()) ||
          await _chosen(localDb) != NotificationDetail.message ||
          await _detail(localDb, chat, [row]) != NotificationDetail.message) {
        return null;
      }
      final text =
          await MessagePeek(localDb, _storage ?? SecureStorageService())
              .text(row);
      // A long one would make the notification too big for Android to take.
      const most = 500;
      return text == null || text.runes.length <= most
          ? text
          : '${String.fromCharCodes(text.runes.take(most))}…';
    } catch (e) {
      debugPrint('[FCM] text not read: ${e.runtimeType}');
      return null;
    } finally {
      if (_db == null && localDb != null) await localDb.close();
    }
  }

  static Future<NotificationDetail> _chosen(AppDatabase db) async =>
      chosenDetail(await db.settingsDao.getSetting(kShowInNotifications));

  static Future<NotificationDetail> _detail(
    AppDatabase db,
    ConversationsTableData? chat,
    Iterable<MessagesTableData> rows,
  ) async =>
      notificationDetail(
        chosen: await _chosen(db),
        hideNames: await _hideNames(),
        disappearing: (chat?.disappearingDuration ?? 0) > 0 ||
            rows.any((r) => (r.disappearAfter ?? 0) > 0),
      );

  /// Mute spec D-1: true while the chat's local `mute_until` is in the
  /// future. Any read failure counts as not muted (never lose a notification).
  static Future<bool> _isMuted(String conversationId) async {
    AppDatabase? localDb;
    try {
      localDb = _db ?? AppDatabase();
      final row =
          await localDb.conversationsDao.getConversationById(conversationId);
      return isMutedAt(row?.muteUntil, DateTime.now());
    } catch (e) {
      debugPrint('[FCM] mute check failed: $e');
      return false;
    } finally {
      if (_db == null && localDb != null) await localDb.close();
    }
  }

  /// Pure mute rule, shared with the UI and tests.
  static bool isMutedAt(DateTime? muteUntil, DateTime now) =>
      muteUntil != null && muteUntil.isAfter(now);

  /// Clears the chat's notification already in the tray: the chat was opened,
  /// read or muted (mute spec D-7).
  static Future<void> cancelChatNotification(String conversationId) =>
      _tray.run(conversationId, () async {
        try {
          await _ensureNotifications();
          await _localNotifications.cancel(conversationId.hashCode);
        } catch (e) {
          debugPrint('[FCM] cancel notification failed: $e');
        }
      });

  /// Signed out: names and texts of that account leave the shade.
  static Future<void> clearAll() async {
    try {
      await _localNotifications.cancelAll();
    } catch (e) {
      debugPrint('[FCM] clearing notifications failed: $e');
    }
  }

  /// A message deleted for everyone leaves its chat's notification too: the
  /// running app heard of it.
  static Future<void> messageDeleted(String serverId) async {
    try {
      final row = await _db?.messagesDao.getMessageByServerId(serverId);
      if (row != null) await _updateChatNotification(row.conversationId);
    } catch (e) {
      debugPrint('[FCM] deleted message left in a notification: $e');
    }
  }

  /// The same for an app that wasn't running: a push with only the ids. The
  /// line goes at once. A wrong push must never cost a message, so what it
  /// says is erased only when the server says so too.
  @visibleForTesting
  static Future<void> handleDeletedPush(Map<String, dynamic> data) async {
    final messageId      = data['message_id'] as String?;
    final conversationId = data['conversation_id'] as String?;
    if (messageId == null || conversationId == null) return;
    await _updateChatNotification(conversationId, remove: messageId);
    await _eraseIfDeleted(messageId).timeout(_restWait, onTimeout: () {});
  }

  /// A text leaves nothing here to open. A photo's files are the app's to
  /// remove, so its row waits for the next catch-up, as anything does that
  /// the server doesn't confirm.
  static Future<void> _eraseIfDeleted(String messageId) async {
    AppDatabase? localDb;
    try {
      localDb = _db ?? AppDatabase();
      final row = await localDb.messagesDao.getMessageByServerId(messageId);
      if (row?.type != 'text') return;
      final r = await _fetchMessage(messageId);
      if (r == null || !r.getBoolValue('is_deleted_for_everyone')) return;
      await IngestBoundary(
        db: localDb,
        epoch: () => 0,
        authValid: () => true,
      ).commit(IngestBatch(tombstones: [messageId]), IngestSource.push);
    } catch (e) {
      debugPrint('[FCM] deletion not confirmed: $e');
    } finally {
      if (_db == null && localDb != null) await localDb.close();
    }
  }

  /// Fetches + caches a single message using a standalone PB client in the
  /// background isolate (the repository singleton isn't available there).
  /// Background-isolate network calls race Android's network bring-up
  /// (Redmi: `Failed host lookup` right after process start) — retry with
  /// backoff so a cold-start FCM pre-cache actually lands.
  static Future<T> _retryNetwork<T>(Future<T> Function() op,
      {int tries = 3}) async {
    for (var i = 1;; i++) {
      try {
        return await op();
      } on ClientException catch (e) {
        // 404 (deleted message / rule-hidden) is terminal — retrying just
        // burns the background isolate's short execution window.
        if (i >= tries || e.statusCode == 404) rethrow;
        debugPrint('[FCM] network retry $i/$tries: $e');
        await Future<void>.delayed(Duration(seconds: 2 * i));
      } catch (e) {
        if (i >= tries) rethrow;
        debugPrint('[FCM] network retry $i/$tries: $e');
        await Future<void>.delayed(Duration(seconds: 2 * i));
      }
    }
  }

  /// The message as the server has it, or null when nobody is signed in.
  /// Throws when no answer comes, and for a 404.
  static Future<RecordModel?> _fetchMessage(String messageId) async {
    final token = await (_storage ?? SecureStorageService()).getAuthToken();
    if (token == null || token.isEmpty) return null;
    final pb = PocketBase(AppConstants.baseUrl);
    pb.authStore.save(token, null);
    return _retryNetwork(() => pb.collection('messages').getOne(messageId));
  }

  /// True when the server says the message was deleted for everyone. A 404 is
  /// not that: a dead sign-in gets one too.
  static Future<bool> _cacheMessageBackground(
      String messageId, String conversationId) async {
    try {
      final localDb = _db ?? AppDatabase();
      final existing = await localDb.messagesDao.getMessageByServerId(messageId);
      if (existing != null) {
        if (_db == null) await localDb.close();
        return false;
      }
      // We can only store the ciphertext row here (no key material in bg
      // isolate); the app decrypts on next open via reconciliation. Storing
      // the row guarantees the message exists locally the moment the app opens.
      final r = await _fetchMessage(messageId);
      if (r == null) {
        if (_db == null) await localDb.close();
        return false;
      }
      // B1: never write a deleted message's ciphertext back to the phone.
      if (r.getBoolValue('is_deleted_for_everyone')) {
        if (_db == null) await localDb.close();
        return true;
      }
      // Keyed on serverId (unique index): when the main isolate already
      // cached this message under a UUID, this updates that row instead of
      // inserting a duplicate bubble.
      await localDb.messagesDao.upsertMessageByServerId(pushRow(r));
      if (_db == null) await localDb.close();
    } catch (e) {
      debugPrint('[FCM] bg cache message error: $e');
    }
    return false;
  }

  /// The row a push saves. The next catch-up starts after it, so a field left
  /// out here stays missing: keep it in step with the repository's
  /// `_companionFromRecord`.
  @visibleForTesting
  static MessagesTableCompanion pushRow(RecordModel r) {
    String? text(String field) {
      final v = r.getStringValue(field);
      return v.isEmpty ? null : v;
    }

    final rawType = r.getStringValue('type');
    final albumId = text('album_id');
    return MessagesTableCompanion.insert(
        localId:        r.id, // deterministic; matches existing row on conflict
        serverId:       Value(r.id),
        conversationId: r.getStringValue('conversation_id'),
        senderId:       r.getStringValue('sender_id'),
        replyToId:      Value(text('reply_to_id')),
        mediaId:        Value(text('media_id')),
        albumId:        Value(albumId),
        albumIndex:     Value(
            albumId == null ? null : r.getIntValue('album_index')),
        type:           rawType == 'file' ? 'document' : rawType,
        encryptedBody:  r.getStringValue('encrypted_body'),
        iv:             r.getStringValue('iv'),
        status:         const Value('delivered'),
        // I3a: the background isolate holds NO key material, so this row is
        // committed ciphertext-only. Defaulting decryptState to the column
        // default 'ready' lied to every post-T9 reader: 'ready' means "a
        // body read WILL succeed" (spec §5.1), so the bubble rendered a
        // permanent placeholder that no repair pass would heal, because the
        // repair query only selects 'pending'/'key_missing' rows.
        // Spec §7: "rows commit as `pending` (or `key_missing` when the key
        // lookup throws) — commit always succeeds regardless of key state."
        // 'pending' is that value here; DecryptPass picks the row up on the
        // next open and resolves it to 'ready' (or 'key_missing').
        decryptState:   const Value('pending'),
        // Signal P1: ciphertext only, still; the envelope queue opens it on
        // the main isolate (the push isolate never touches keys).
        scheme:         Value(r.getIntValue('scheme')),
        envelope:       Value(text('envelope')),
        disappearAfter: Value(r.getIntValue('disappear_after') > 0
            ? r.getIntValue('disappear_after')
            : null),
        createdAt:      DateTime.tryParse(r.created) ?? DateTime.now(),
        updatedAt:      DateTime.now(),
      );
  }

  // ── Mark delivered ─────────────────────────────────────────────

  static Future<void> _markDelivered(
    String messageId,
    String conversationId,
  ) async {
    AppDatabase? localDb;
    try {
      final localStorage = _storage ?? SecureStorageService();
      localDb = _db ?? AppDatabase();

      // Restore auth token.
      String? token = await localStorage.getAuthToken();
      if (token == null || token.isEmpty) return;

      final myId = await localDb.settingsDao
          .getSetting(AppSettingsKeys.currentUserId);
      if (myId == null || myId.isEmpty) return;

      final pb = PocketBase(AppConstants.baseUrl);
      pb.authStore.save(token, null);

      // Check if receipt already exists.
      final existing = await _retryNetwork(
          () => pb.collection('message_receipts').getList(
                filter: 'message_id="$messageId"&&recipient_id="$myId"',
                perPage: 1,
              ));

      final nowUtc = DateTime.now().toUtc().toIso8601String();
      if (existing.items.isEmpty) {
        try {
          await _retryNetwork(() => pb.collection('message_receipts').create(
                body: {
                  'message_id':   messageId,
                  'conversation_id': conversationId,
                  'recipient_id': myId,
                  'delivered_at': nowUtc,
                },
              ));
        } catch (_) {
          // Unique-index race — re-read and update if still undelivered.
          // All three calls ride _retryNetwork too (plan Task 5): the
          // race path runs on the same cold-start network as the create.
          final again = await _retryNetwork(
            () => pb.collection('message_receipts').getList(
                  filter: 'message_id="$messageId"&&recipient_id="$myId"',
                  perPage: 1,
                ),
          );
          if (again.items.isNotEmpty &&
              again.items.first.getStringValue('delivered_at').isEmpty) {
            await _retryNetwork(() => pb
                .collection('message_receipts')
                .update(again.items.first.id, body: {'delivered_at': nowUtc}));
          }
        }
      } else if (existing.items.first.getStringValue('delivered_at').isEmpty) {
        await _retryNetwork(() => pb.collection('message_receipts').update(
              existing.items.first.id,
              body: {'delivered_at': nowUtc},
            ));
      }

      debugPrint('[FCM] Marked delivered: $messageId');
    } catch (e) {
      debugPrint('[FCM] markDelivered error: $e');
    } finally {
      // Only close a DB we created here (never the shared singleton).
      if (_db == null && localDb != null) {
        await localDb.close();
      }
    }
  }

  // ── Show notification ──────────────────────────────────────────

  static (String title, String body) notificationText({
    required String type,
    required Map data,
    required bool hideNames,
  }) {
    if (hideNames) {
      return switch (type) {
        'new_message' => ('Kuch Bhi', 'New message'),
        'friend_request' => ('Kuch Bhi', 'New friend request'),
        'group_invite' => ('Kuch Bhi', 'New group invite'),
        _ => ('Kuch Bhi', 'New message'),
      };
    }
    switch (type) {
      case 'friend_request':
        final fromName = (data['from_user_name'] as String?)?.trim();
        return (
          'Friend request',
          fromName != null && fromName.isNotEmpty
              ? '$fromName wants to connect'
              : 'You have a new friend request',
        );
      case 'group_invite':
        final inviterName = (data['inviter_name'] as String?)?.trim();
        final convName = (data['conversation_name'] as String?)?.trim();
        final groupName = convName != null && convName.isNotEmpty ? convName : 'a group';
        return (
          'Group invite',
          inviterName != null && inviterName.isNotEmpty
              ? '$inviterName invited you to $groupName'
              : 'You were invited to $groupName',
        );
      default:
        // Only when the phone's own data can't be read; the chat's name and
        // the kind come from [notificationLines] otherwise.
        return (_senderName(data), conversationPreviewLabel('text'));
    }
  }

  static String _senderName(Map data) {
    final name = (data['sender_name'] as String?)?.trim() ?? '';
    return name.isEmpty ? 'Someone' : name;
  }

  /// What a chat's notification says for [messages], oldest first: one line
  /// per message, the same kind in a row from one person as a number, an album
  /// as one line. [rows] are the cached rows by server id; a message without
  /// one is a plain new message. [texts], by server id, are the messages that
  /// may show themselves. Deleted messages and group news say nothing.
  @visibleForTesting
  static List<NotificationLine> notificationLines(
    List<PushedMessage> messages,
    Map<String, MessagesTableData> rows, {
    Map<String, String> texts = const {},
  }) {
    final lines = <({PushedMessage from, DateTime? at, String? album, String? own, List<String> types})>[];
    for (final m in messages) {
      final row = rows[m.id];
      if (row != null &&
          (row.type == 'system' ||
              row.isDeletedForEveryone ||
              row.isDeletedForMe)) {
        continue;
      }
      final type = row?.type ?? 'text';
      final album = row?.albumId;
      final own = texts[m.id];
      final same = album != null
          ? lines.where((l) => l.album == album).firstOrNull
          : lines.lastOrNull;
      if (same != null &&
          own == null &&
          same.own == null &&
          same.from.senderId == m.senderId &&
          same.album == album &&
          (album != null ||
              conversationPreviewLabel(same.types.first) ==
                  conversationPreviewLabel(type))) {
        same.types.add(type);
      } else {
        lines.add((
          from: m,
          at: row?.createdAt,
          album: album,
          own: own,
          types: [type],
        ));
      }
    }
    return [
      for (final l in lines)
        (
          from: l.from,
          at: l.at,
          own: l.own != null,
          text: l.own ??
              switch ((l.types.length, l.album)) {
                (1, _) => conversationPreviewLabel(l.types.first),
                (_, String()) => albumTypesLabel(l.types),
                (final n, _) =>
                  '$n ${conversationPreviewLabel(l.types.first).toLowerCase()}s',
              },
        ),
    ];
  }

  static Future<bool> _hideNames() async {
    final storage = _storage ?? SecureStorageService();
    String? raw;
    try {
      raw = await storage.read(key: 'app_lock');
    } catch (_) {
      return true;
    }
    if (raw == null) return false;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map || !decoded.containsKey('hideNames')) return true;
      return decoded['hideNames'] == true;
    } catch (_) {
      return true;
    }
  }

  /// Requests and invites name people too.
  static Future<bool> _noNames() async {
    if (await _hideNames()) return true;
    AppDatabase? localDb;
    try {
      localDb = _db ?? AppDatabase();
      return await _chosen(localDb) == NotificationDetail.nothing;
    } catch (_) {
      return true;
    } finally {
      if (_db == null && localDb != null) await localDb.close();
    }
  }

  /// The texts a chat's notification shows now, by message id. It is the only
  /// place that keeps them.
  static Future<Map<String, String>> _shownTexts(int id) async {
    final style = await _localNotifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.getActiveNotificationMessagingStyle(id);
    return {
      for (final m in style?.messages ?? const <Message>[])
        ?m.person?.uri: m.text,
    };
  }

  /// What notifications may show has changed: the ones in the tray follow,
  /// without a sound.
  static Future<void> redrawNotifications() async {
    const prefix = 'notification_';
    try {
      final chats = await _db?.settingsDao.watchPrefix(prefix).first;
      for (final key in chats?.keys ?? const <String>[]) {
        await _updateChatNotification(key.substring(prefix.length));
      }
    } catch (e) {
      debugPrint('[FCM] redraw failed: $e');
    }
  }

  /// One change to a chat's notification at a time: each builds on what the
  /// last one shows.
  static final _tray = SerialPerKey();

  /// Draws a chat's notification again: with [add], a message that just came
  /// (this one may ring), or without a sound after [remove] or a change to a
  /// message it already stands for. Swiped away, it starts over with [add].
  /// [texts]: what was just opened, by message id.
  static Future<void> _updateChatNotification(
    String conversationId, {
    PushedMessage? add,
    String? remove,
    Map<String, String> texts = const {},
  }) =>
      _tray.run(conversationId, () async {
        try {
          if (conversationId == activeConversationId) return; // on screen
          await _ensureNotifications();
          final id = conversationId.hashCode;
          final showing = (await _localNotifications.getActiveNotifications())
              .any((n) => n.id == id);
          if (add == null && !showing) return;

          // Until the phone's own choice is read, no name.
          var detail = NotificationDetail.nothing;
          var title = add?.name ?? '';
          var lines = <NotificationLine>[
            if (add != null)
              (
                from: add,
                text: conversationPreviewLabel('text'),
                at: null,
                own: false,
              ),
          ];
          var isGroup = false;
          var quiet = add == null;
          final db = _db ?? AppDatabase();
          try {
            // Which messages the shown notification stands for. Android
            // doesn't give it back, and sign-out empties this table.
            final key = 'notification_$conversationId';
            final before = showing
                ? decodePushed(await db.settingsDao.getSetting(key))
                : const <PushedMessage>[];
            if (add == null && before.isEmpty) return; // an older build's
            final messages = [
              for (final m in before)
                if (m.id != remove && m.id != add?.id) m,
              ?add,
            ];
            final rows = {
              for (final r in await db.messagesDao
                  .getMessagesByServerIds([for (final m in messages) m.id]))
                r.serverId!: r,
            };
            if (add != null && notificationLines([add], rows).isEmpty) {
              return; // group news, or deleted already: no sound for it
            }
            final chat =
                await db.conversationsDao.getConversationById(conversationId);
            detail = await _detail(db, chat, rows.values);
            lines = notificationLines(messages, rows, texts: {
              if (detail == NotificationDetail.message) ...{
                if (showing) ...await _shownTexts(id),
                ...texts,
              },
            });
            await db.settingsDao.setSetting(key, encodePushed(messages));
            // An album is one push per photo: only the first one rings.
            final album = rows[add?.id]?.albumId;
            quiet = quiet ||
                album != null &&
                    before.any((m) =>
                        m.id != add.id && rows[m.id]?.albumId == album);
            isGroup = chat?.type == 'group';
            final name = chat?.name?.trim() ?? '';
            if (isGroup) {
              title = name.isEmpty ? 'Group' : name;
            } else if (lines.isNotEmpty) {
              title = lines.last.from.name;
            }
          } catch (e) {
            // Never lose a notification: [add] shows as a plain new message.
            debugPrint('[FCM] notification lines failed: ${e.runtimeType}');
            if (add == null) return;
          } finally {
            if (_db == null) await db.close();
          }

          if (lines.isEmpty) {
            if (showing) await _localNotifications.cancel(id);
            return;
          }
          final last = lines.last;
          var body = isGroup ? '${last.from.name}: ${last.text}' : last.text;
          final nothing = detail == NotificationDetail.nothing;
          if (nothing) {
            (title, body) = notificationText(
                type: 'new_message', data: const {}, hideNames: true);
          }
          await _localNotifications.show(
            id,
            title,
            body,
            NotificationDetails(
              android: AndroidNotificationDetails(
                _msgChannelId, _msgChannelName,
                importance: Importance.high,
                priority:   Priority.high,
                onlyAlertOnce: quiet,
                styleInformation: nothing
                    ? null
                    : MessagingStyleInformation(
                        const Person(name: 'You'),
                        conversationTitle: isGroup ? title : null,
                        groupConversation: isGroup,
                        messages: [
                          for (final l in lines)
                            Message(
                              l.text,
                              l.at ?? DateTime.now(),
                              Person(
                                key: l.from.senderId,
                                name: l.from.name,
                                // Finds the text again: [_shownTexts].
                                uri: l.own ? l.from.id : null,
                              ),
                            ),
                        ],
                      ),
              ),
            ),
            payload: 'chat:$conversationId',
          );
        } catch (e) {
          debugPrint('[FCM] chat notification: $e');
        }
      });

  static String encodePushed(List<PushedMessage> messages) =>
      jsonEncode([for (final m in messages) [m.id, m.senderId, m.name]]);

  static List<PushedMessage> decodePushed(String? raw) => [
        if (raw != null)
          for (final m in jsonDecode(raw) as List)
            (
              id: m[0] as String,
              senderId: m[1] as String,
              name: m[2] as String,
            ),
      ];

  /// A friend request or a group invite. Safe in the background isolate:
  /// touches no repository/PB.
  @visibleForTesting
  static Future<void> showRequest(Map<String, dynamic> data) async {
    try {
      await _ensureNotifications();
      final type = data['type'] as String;
      final (title, body) = notificationText(
        type: type,
        data: data,
        hideNames: await _noNames(),
      );
      final id = type == 'group_invite'
          ? data['invite_id'] as String? ?? 'inv'
          : data['request_id'] as String? ?? 'req';
      await _localNotifications.show(
        id.hashCode,
        title,
        body,
        const NotificationDetails(
          android: AndroidNotificationDetails(
            _reqChannelId, _reqChannelName,
            importance: Importance.defaultImportance,
            priority:   Priority.defaultPriority,
          ),
        ),
        payload: 'friend_requests', // both are on the Requests screen
      );
    } catch (e) {
      debugPrint('[FCM] showRequest: $e');
    }
  }
}
