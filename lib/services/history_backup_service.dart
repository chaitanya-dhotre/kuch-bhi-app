import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/crypto/kb_crypto.dart';
import '../core/crypto/legacy_crypto.dart';
import '../core/decrypt/decrypt_pass.dart';
import '../core/decrypt/device_key_store.dart';
import '../core/network/pocketbase_client.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/backup_queue_store.dart';
import '../data/local/database/content_key_store.dart';
import '../data/local/secure_storage/secure_storage_service.dart';
import 'encryption_service.dart';
import 'signal_providers.dart';

/// Settings (signal-protocol.md P3). All are wiped at sign-out like every
/// other setting; the backup public key and epoch live in the `id3_` slot.
const kHistoryBackupOn = 'history_backup_on'; // 'false' = off; unset = on
const kHistoryPausedSetting = 'history_backup_paused'; // "Later" was tapped
const kHistoryPromptShown = 'history_prompt_shown';
const kHistoryFirstUploadDone = 'history_first_upload_done'; // P6 reads it
/// Set by a restore, cleared when the history sync has every chat's rows:
/// [HistoryBackupService.collect] skips a key whose message isn't here yet.
const kHistoryRowsDue = 'history_rows_due';
const _kPinsAt = 'history_pins_at'; // newest contact_keys.updated_at queued
const _kFloors = 'history_floors'; // {chat: scheme} queued
const _kLegacy = 'history_legacy'; // ["chat|ver|fingerprint", …] queued
const _kOldEpochs = 'history_old_epochs'; // epochs to delete once uploaded

/// §6: a chunk is cut at 200 entries or 150,000 characters of sealed text.
const kChunkEntries = 200;
const kChunkChars = 150000;

/// §6 compaction: an epoch this long is uploaded again under a new one.
const kCompactAt = 500;

/// X-Wing ciphertext (1,120) ‖ nonce (12) ‖ … ‖ GCM tag (16).
const _sealOverhead = 1120 + 12 + 16;

/// One `history_backup` row.
class BackupChunk {
  const BackupChunk({
    required this.id,
    required this.user,
    required this.epoch,
    required this.seq,
    required this.sealed,
  });

  final String id;
  final String user;
  final String epoch;
  final int seq;
  final String sealed;
}

/// The server side of the backup, so tests can run without PocketBase.
abstract class BackupServer {
  /// [onProgress]: chunks downloaded so far, of how many.
  Future<List<BackupChunk>> list(
    String userId, {
    void Function(int done, int total)? onProgress,
  });

  /// False when the chunk's number is taken: an earlier create landed, but
  /// its answer or the saved slot was lost.
  Future<bool> create(BackupChunk chunk);
  Future<void> delete(String id);
}

class PbBackupServer implements BackupServer {
  PbBackupServer(this._client);

  final PocketBaseClient _client;
  RecordService get _col => _client.pb.collection('history_backup');

  static const _page = 20;

  /// Page by page, as `getFullList` does it, so a restore can show how far
  /// it is (chunks are up to ~200 KB each).
  @override
  Future<List<BackupChunk>> list(
    String userId, {
    void Function(int done, int total)? onProgress,
  }) async {
    final out = <BackupChunk>[];
    for (var page = 1; ; page++) {
      final res = await _col.getList(
        page: page,
        perPage: _page,
        filter: 'user = "$userId"',
        sort: 'epoch,seq',
      );
      for (final r in res.items) {
        out.add(
          BackupChunk(
            id: r.id,
            user: userId,
            epoch: r.getStringValue('epoch'),
            seq: r.getIntValue('seq'),
            sealed: r.getStringValue('sealed'),
          ),
        );
      }
      onProgress?.call(out.length, res.totalItems);
      if (res.items.length < _page) return out;
    }
  }

  @override
  Future<bool> create(BackupChunk c) async {
    try {
      await _col.create(body: {
        'id': c.id,
        'user': c.user,
        'epoch': c.epoch,
        'seq': c.seq,
        'sealed': c.sealed,
      });
      return true;
    } on ClientException catch (e) {
      // The server names its unique index (user, epoch, seq), not the id.
      final data = e.response['data'];
      if (e.statusCode == 400 &&
          data is Map &&
          data.values.any(
            (f) => f is Map && f['code'] == 'validation_not_unique',
          )) {
        return false;
      }
      rethrow;
    }
  }

  @override
  Future<void> delete(String id) async {
    try {
      await _col.delete(id);
    } on ClientException catch (e) {
      if (e.statusCode != 404) rethrow; // already gone
    }
  }
}

/// The `id3_backup_pub_<uid>` slot (§3).
class BackupSlot {
  const BackupSlot(this.pub, this.epoch, this.nextSeq);

  final Uint8List pub;
  final String epoch;
  final int nextSeq;

  String encode() => jsonEncode({
        'v': 1,
        'pub': base64.encode(pub),
        'epoch': epoch,
        'next_seq': nextSeq,
      });

  static BackupSlot? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      if (j['v'] != 1) return null;
      return BackupSlot(base64.decode(j['pub'] as String),
          j['epoch'] as String, j['next_seq'] as int);
    } catch (_) {
      return null;
    }
  }
}

/// What a restore found.
class HistoryRestoreReport {
  const HistoryRestoreReport({
    required this.messages,
    required this.unopenable,
  });

  /// Content keys written.
  final int messages;

  /// Epochs this recovery key can't open: epoch → chunk count. The screen
  /// offers to delete them ("Delete 1 backup this key can't open?").
  final Map<String, int> unopenable;
}

typedef ChunkOpener = Future<List<Uint8List?>> Function(
  String recoveryKey,
  String userId,
  List<(Uint8List, List<int>)> chunks,
);

/// §6 xwing_open runs off the UI isolate, with its own library handle.
Future<List<Uint8List?>> _openInIsolate(
  String recoveryKey,
  String userId,
  List<(Uint8List, List<int>)> chunks,
) =>
    Isolate.run(() => KbCrypto().xwingOpen(recoveryKey, userId, chunks));

/// The history backup (signal-protocol.md §6, P3): a log of content keys,
/// pins, floors and legacy chat/group keys, sealed with X-Wing to the
/// backup public key derived from the recovery key, uploaded in chunks to
/// the owner-only `history_backup` collection.
///
/// Entries reach [BackupQueueStore] by [collect], which diffs the sources
/// against what was already queued: content keys by their `backed_up` flag,
/// pins by `updated_at`, floors and legacy keys against a setting. A change
/// therefore can't be lost between its write and the queue, and a key
/// deleted before upload is never uploaded.
class HistoryBackupService {
  HistoryBackupService({
    required this.db,
    required this.storage,
    required DeviceKeyStore device,
    required this.server,
    KbCrypto Function()? crypto,
    ChunkOpener? opener,
    this.onKeysRestored,
    this.serverKeysOf,
    this.serverIdentitiesOf,
    this.onLegacyState,
  })  : queue = BackupQueueStore(db, device),
        keys = ContentKeyStore(db, device),
        _cryptoFactory = crypto ?? KbCrypto.new,
        _opener = opener ?? _openInIsolate;

  final AppDatabase db;
  final SecureStorageService storage;
  final BackupServer server;
  final BackupQueueStore queue;
  final ContentKeyStore keys;
  final KbCrypto Function() _cryptoFactory;
  final ChunkOpener _opener;
  KbCrypto? _cryptoInstance;
  KbCrypto get _crypto => _cryptoInstance ??= _cryptoFactory();

  /// After a restore wrote group-key versions into the vault (the
  /// provider drops `EncryptionService`'s in-memory copy).
  final void Function()? onKeysRestored;

  /// The server's frozen old key (`key_bundles.legacy_pub`) of each id, for
  /// restoring verified pins (§6 step 3). Null or a failure: the local users
  /// table.
  final Future<Map<String, String>> Function(List<String> ids)? serverKeysOf;

  /// Signal P4: each friend's current `key_bundles.identity_key`, so a
  /// restored identity pin keeps "verified" only while it still matches.
  final Future<Map<String, String>> Function(List<String> ids)?
  serverIdentitiesOf;

  /// Signal P6 (§10): `uploaded` once the first upload (legacy entries
  /// included) is done, or `backup_off`; written to `key_bundles`.
  final Future<void> Function(String state)? onLegacyState;

  Timer? _timer;
  Future<bool>? _running;

  // ── State ────────────────────────────────────────────────────────

  Future<String?> _uid() => storage.getCurrentUserId();
  static String _slotName(String uid) => 'id3_backup_pub_$uid';

  /// '1' = signed out here since the last restore, '0' = settled. A slot of
  /// its own, not part of [BackupSlot]: an upload cut off by the sign-out
  /// still writes that one late.
  static String _owedName(String uid) => 'id3_restore_owed_$uid';

  Future<BackupSlot?> slot() async {
    final uid = await _uid();
    return uid == null
        ? null
        : BackupSlot.decode(await storage.read(key: _slotName(uid)));
  }

  Future<void> _saveSlot(String uid, BackupSlot s) =>
      storage.write(key: _slotName(uid), value: s.encode());

  Future<bool> isOn() async =>
      await db.settingsDao.getSetting(kHistoryBackupOn) != 'false';

  /// Whether new message keys go to the server at all: on, and not paused.
  Future<bool> savesKeys() async => await isOn() && await slot() != null;

  /// True when backup is on but this phone has no backup public key: the
  /// prompt was put off, or never shown.
  Future<bool> needsKey() async => await isOn() && await slot() == null;

  /// Before the sign-out wipe: the keys it deletes are only in the backup,
  /// so after the next sign-in here the recovery key is asked for again.
  Future<void> oweRestore() async {
    final uid = await _uid();
    if (uid == null || !await savesKeys()) return;
    await storage.write(key: _owedName(uid), value: '1');
  }

  /// Nothing left to bring back: restored, or there is no backup to restore.
  Future<void> settleRestore() async {
    final uid = await _uid();
    if (uid != null) await storage.write(key: _owedName(uid), value: '0');
  }

  /// True while this phone holds the backup key but not the older messages'
  /// keys. Until then nothing may delete the chunks on the server.
  Future<bool> restoreOwed() async {
    final uid = await _uid();
    if (uid == null || !await savesKeys()) return false;
    final mark = await storage.read(key: _owedName(uid));
    if (mark != null) return mark == '1';
    // Signed back in on a build before the mark: my own messages up to some
    // moment are all locked. After a restore older ones open.
    const mine = "m.sender_id = ?1 AND m.scheme >= 2 AND "
        'coalesce(m.disappear_after, 0) = 0 AND '
        'm.is_deleted_for_everyone = 0 AND m.is_deleted_for_me = 0';
    final row = await db.customSelect(
      'SELECT max(m.created_at) AS locked, (SELECT min(m.created_at) FROM '
      'messages_table m JOIN content_keys ck ON ck.message_id = '
      'coalesce(m.record_id, m.server_id) WHERE $mine) AS open '
      "FROM messages_table m WHERE $mine AND m.decrypt_reason = "
      "'content_key_lost'",
      variables: [Variable.withString(uid)],
    ).getSingle();
    final locked = row.read<int?>('locked'), open = row.read<int?>('open');
    return locked != null && (open == null || open > locked);
  }

  static String _newEpoch() {
    const a = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final r = Random.secure();
    return List.generate(16, (_) => a[r.nextInt(a.length)]).join();
  }

  /// A deterministic record id per (user, epoch, seq).
  static String chunkId(String uid, String epoch, int seq) =>
      DecryptPass.fingerprintOf(utf8.encode('$uid|$epoch|$seq'))
          .substring(0, 15);

  static List<int> chunkAad(String uid, String epoch, int seq) =>
      utf8.encode('kb-bk-v1|$uid|$epoch|$seq');

  // ── The recovery key ─────────────────────────────────────────────

  /// Derives and keeps the public keys of [recoveryKey] (canonical form),
  /// starting a new epoch. The key itself is used only inside this call.
  /// With [deleteOld] the previous epoch is deleted once the new one is
  /// uploaded (a change with the current key, §7); [deleteOldNow] deletes
  /// it at once (a change without it, before a reset key exists). While a
  /// restore is owed neither does: it holds keys this phone doesn't have.
  Future<void> setRecoveryKey(
    String recoveryKey, {
    bool deleteOld = false,
    bool deleteOldNow = false,
  }) async {
    final uid = await _uid();
    if (uid == null) throw StateError('no signed-in user');
    final d = _crypto.recoveryDerive(recoveryKey, uid);
    await storage.write(
      key: 'id3_reset_pub_$uid',
      value: jsonEncode({'v': 1, 'pub': base64.encode(d.resetPublic)}),
    );
    final old = await restoreOwed() ? null : await slot();
    await _saveSlot(uid, BackupSlot(d.xwingPublic, _newEpoch(), 0));
    await db.settingsDao.deleteSetting(kHistoryPausedSetting);
    await _requeueEverything();
    if (old != null && deleteOldNow) {
      await _deleteEpoch(uid, old.epoch);
    } else if (old != null && deleteOld) {
      await _addOldEpoch(old.epoch);
    }
  }

  Future<void> _addOldEpoch(String epoch) async {
    final list = await _oldEpochs();
    if (!list.contains(epoch)) list.add(epoch);
    await db.settingsDao.setSetting(_kOldEpochs, jsonEncode(list));
  }

  Future<List<String>> _oldEpochs() async {
    final raw = await db.settingsDao.getSetting(_kOldEpochs);
    return raw == null ? <String>[] : (jsonDecode(raw) as List).cast<String>();
  }

  /// A new epoch re-sends everything: forget what was queued.
  Future<void> _requeueEverything() async {
    await db.transaction(() async {
      await queue.clear();
      await db.customStatement('UPDATE content_keys SET backed_up = 0');
      for (final k in [_kPinsAt, _kFloors, _kLegacy]) {
        await db.settingsDao.deleteSetting(k);
      }
    });
  }

  // ── Collecting entries ───────────────────────────────────────────

  /// Moves every change not yet queued into [queue]. Disappearing messages
  /// are never queued; a sent message waits until the server has it.
  Future<void> collect() async {
    while (await _collectMessages() > 0) {}
    await _collectPins();
    await _collectFloors();
    await _collectLegacy();
  }

  /// The keys (`ck`) that belong in the backup and aren't queued yet.
  static const _notQueued =
      'JOIN messages_table m ON m.server_id = ck.message_id '
      'OR m.record_id = ck.message_id '
      'WHERE ck.backed_up = 0 AND m.server_id IS NOT NULL '
      'AND coalesce(m.disappear_after, 0) = 0';

  Future<int> _collectMessages() async {
    final rows = await db.customSelect(
      'SELECT ck.message_id AS id, ck.sealed AS sealed, '
      'm.conversation_id AS chat FROM content_keys ck $_notQueued LIMIT 200',
    ).get();
    if (rows.isEmpty) return 0;
    await db.transaction(() async {
      for (final r in rows) {
        final id = r.read<String>('id');
        final sealed = r.read<Uint8List>('sealed');
        final ck = await keys.get(id);
        if (ck != null) {
          final media = await keys.mediaForMessage(id);
          await queue.add({
            't': 'msg',
            'id': id,
            'chat': r.read<String>('chat'),
            'ck': base64.encode(ck),
            if (media.isNotEmpty)
              'media': [
                for (final m in media)
                  {
                    'id': m.mediaId,
                    'k': base64.encode(m.key),
                    if (m.fileNonce.isNotEmpty) 'fn': base64.encode(m.fileNonce),
                    if (m.thumbNonce?.isNotEmpty ?? false)
                      'tn': base64.encode(m.thumbNonce!),
                    'h': m.fileSha256,
                    if (m.thumbSha256 != null) 'th': m.thumbSha256,
                  },
              ],
          });
        }
        // Only the key that was read: a key replaced meanwhile stays queued.
        await db.customStatement(
          'UPDATE content_keys SET backed_up = 1 WHERE message_id = ? '
          'AND sealed = ?',
          [id, sealed],
        );
      }
    });
    return rows.length;
  }

  Future<void> _collectPins() async {
    final since =
        int.tryParse(await db.settingsDao.getSetting(_kPinsAt) ?? '') ?? -1;
    final rows = await db.customSelect(
      'SELECT user_id, key, verified, updated_at, identity_key, reset_key, '
      'id_state, id_changed_at FROM contact_keys '
      'WHERE updated_at > ? ORDER BY updated_at',
      variables: [Variable.withInt(since)],
    ).get();
    // Pins made since signing back in are the server's word, and newer than
    // the backup's checked ones: they wait until those are back.
    if (rows.isEmpty || await restoreOwed()) return;
    await db.transaction(() async {
      for (final r in rows) {
        final ik = r.read<String?>('identity_key');
        await queue.add({
          // An identity pin (signal P4, §6) has a kind of its own: builds 5–8
          // take changed-at from `t`, so a `pin` with `ik` would leave them a
          // pin they can't read. They skip a kind they don't know.
          't': ik == null ? 'pin' : 'idpin',
          'user': r.read<String>('user_id'),
          'x': r.read<String>('key'),
          'ver': r.read<int>('verified') == 1,
          'at': r.read<int>('updated_at'),
          if (ik != null) ...{
            'ik': ik,
            'rk': r.read<String?>('reset_key'),
            'st': r.read<String?>('id_state'),
            'ca': r.read<int?>('id_changed_at'),
          },
        });
      }
      await db.settingsDao
          .setSetting(_kPinsAt, '${rows.last.read<int>('updated_at')}');
    });
  }

  Future<void> _collectFloors() async {
    final raw = await db.settingsDao.getSetting(_kFloors);
    final sent = raw == null
        ? <String, dynamic>{}
        : jsonDecode(raw) as Map<String, dynamic>;
    final floors = await db.chatFloors.all();
    final changed = {
      for (final e in floors.entries)
        if (sent[e.key] != e.value.scheme) e.key: e.value,
    };
    if (changed.isEmpty) return;
    await db.transaction(() async {
      for (final e in changed.entries) {
        await queue.add({
          't': 'floor',
          'chat': e.key,
          'scheme': e.value.scheme,
          'first_at': e.value.firstAt,
        });
        sent[e.key] = e.value.scheme;
      }
      await db.settingsDao.setSetting(_kFloors, jsonEncode(sent));
    });
  }

  /// The chat keys and group-key versions in the vault, as (chat, version,
  /// key); version 0 is a 1:1 chat key.
  Future<List<(String, int, String)>> _legacyKeys() async {
    final out = <(String, int, String)>[];
    for (final e in (await storage.readKeyEntries()).entries) {
      if (e.value.isEmpty) continue;
      if (e.key.startsWith('contact_key_')) {
        // contact_key_<chat>_<their public key>; ids have no underscore.
        final rest = e.key.substring('contact_key_'.length);
        final i = rest.indexOf('_');
        if (i > 0) out.add((rest.substring(0, i), 0, e.value));
      } else if (e.key.startsWith('group_key_')) {
        final rest = e.key.substring('group_key_'.length);
        final i = rest.lastIndexOf('_');
        final v = i < 0 ? null : int.tryParse(rest.substring(i + 1));
        if (v != null) out.add((rest.substring(0, i), v, e.value));
      }
    }
    return out;
  }

  Future<void> _collectLegacy() async {
    final raw = await db.settingsDao.getSetting(_kLegacy);
    final sent = raw == null
        ? <String>{}
        : (jsonDecode(raw) as List).cast<String>().toSet();
    final fresh = <(String, int, String, String)>[];
    for (final (chat, ver, k) in await _legacyKeys()) {
      final tag =
          '$chat|$ver|${DecryptPass.fingerprintOf(utf8.encode(k)).substring(0, 8)}';
      if (!sent.contains(tag)) fresh.add((chat, ver, k, tag));
    }
    if (fresh.isEmpty) return;
    await db.transaction(() async {
      for (final (chat, ver, k, tag) in fresh) {
        await queue.add({'t': 'legacy', 'chat': chat, 'ver': ver, 'k': k});
        sent.add(tag);
      }
      await db.settingsDao.setSetting(_kLegacy, jsonEncode(sent.toList()));
    });
  }

  // ── Uploading ────────────────────────────────────────────────────

  /// Collects, then uploads the queue as chunks. Returns true when the
  /// queue is empty afterwards. Never throws: a failed upload leaves the
  /// entries queued for the next trigger. One run at a time.
  Future<bool> upload() {
    final running = _running;
    if (running != null) return running;
    final run = _upload().whenComplete(() => _running = null);
    _running = run;
    return run;
  }

  Future<bool> _upload() async {
    try {
      if (!await isOn()) {
        await onLegacyState?.call('backup_off');
        return true;
      }
      final uid = await _uid();
      var s = await slot();
      if (uid == null || s == null) return false;
      await collect();
      while (true) {
        if (await _uid() != uid) return false; // signed out meanwhile
        final batch = await queue.oldest(kChunkEntries);
        if (batch.isEmpty) break;
        final entries = <Map<String, Object?>>[];
        final taken = <int>[];
        var chars = 0;
        for (final (seq, entry) in batch) {
          if (entry != null) {
            final next = _sealedChars([...entries, entry]);
            if (entries.isNotEmpty && next > kChunkChars) break;
            entries.add(entry);
            chars = next;
          }
          taken.add(seq);
        }
        if (entries.isNotEmpty) {
          final sealed = base64.encode(_crypto.xwingSeal(
            s!.pub,
            utf8.encode(jsonEncode({'v': 1, 'entries': entries})),
            chunkAad(uid, s.epoch, s.nextSeq),
          ));
          assert(sealed.length == chars);
          final saved = await server.create(BackupChunk(
            id: chunkId(uid, s.epoch, s.nextSeq),
            user: uid,
            epoch: s.epoch,
            seq: s.nextSeq,
            sealed: sealed,
          ));
          s = BackupSlot(s.pub, s.epoch, s.nextSeq + 1);
          await _saveSlot(uid, s);
          // What is there may hold less than this batch, so the batch goes
          // again under the next number; a restore reads an entry twice.
          if (!saved) continue;
        }
        await queue.remove(taken);
      }
      if (await db.settingsDao.getSetting(kHistoryFirstUploadDone) == null) {
        await db.settingsDao.setSetting(kHistoryFirstUploadDone, 'true');
      }
      await onLegacyState?.call('uploaded');
      for (final old in await _oldEpochs()) {
        await _deleteEpoch(uid, old);
        final left = (await _oldEpochs())..remove(old);
        await db.settingsDao.setSetting(_kOldEpochs, jsonEncode(left));
      }
      if (s!.nextSeq >= kCompactAt) {
        await compact();
      }
      return true;
    } catch (e) {
      debugPrint('[Backup] upload stopped: ${e.runtimeType}');
      return false;
    }
  }

  static int _sealedChars(List<Map<String, Object?>> entries) {
    final n = utf8.encode(jsonEncode({'v': 1, 'entries': entries})).length +
        _sealOverhead;
    return 4 * ((n + 2) ~/ 3);
  }

  /// §6 compaction: everything this phone still holds under a new epoch,
  /// then the old epoch's chunks are deleted. Drops deleted messages' keys.
  /// Waits for an owed restore, and for the history download after one, or
  /// it would drop the keys only the server still has.
  Future<void> compact() async {
    final uid = await _uid();
    final s = await slot();
    if (uid == null || s == null || await restoreOwed()) return;
    if (await db.settingsDao.getSetting(kHistoryRowsDue) != null) return;
    await _saveSlot(uid, BackupSlot(s.pub, _newEpoch(), 0));
    await _requeueEverything();
    await _addOldEpoch(s.epoch);
    await _upload();
  }

  Future<void> _deleteEpoch(String uid, String epoch) async {
    for (final c in await server.list(uid)) {
      if (c.epoch == epoch) await server.delete(c.id);
    }
  }

  /// Hourly while the app is in the foreground ([start] / [stop] follow
  /// the app lifecycle); each tick uploads whatever is queued.
  void start() {
    _timer ??= Timer.periodic(const Duration(hours: 1), (_) => upload());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// Whether signing out now would lose message keys that only this phone
  /// has. False with backup off or paused: nothing is ever saved then.
  Future<bool> hasUnsavedMessages() async {
    if (!await savesKeys()) return false;
    final fresh = await db.customSelect(
      'SELECT 1 FROM content_keys ck $_notQueued LIMIT 1',
    ).get();
    if (fresh.isNotEmpty) return true;
    // 'legacy': the chat keys that open messages from before the switch.
    return (await queue.oldest(await queue.count())).any(
      (e) => e.$2?['t'] == 'msg' || e.$2?['t'] == 'legacy',
    );
  }

  /// Before sign-out: everything still waiting goes up, given at most
  /// [limit]; no request when nothing waits. True when no message key would
  /// be lost by the wipe.
  Future<bool> lastUpload({Duration limit = const Duration(seconds: 8)}) async {
    if (!await savesKeys()) return true;
    try {
      await _uploadAll().timeout(limit);
    } catch (_) {
      debugPrint('[Backup] last upload cut off');
    }
    return !await hasUnsavedMessages();
  }

  Future<void> _uploadAll() async {
    // A run that already collected misses whatever came after.
    await _running;
    while (true) {
      await collect();
      if (await queue.count() == 0 && (await _oldEpochs()).isEmpty) return;
      if (!await upload()) return;
    }
  }

  // ── On and off ───────────────────────────────────────────────────

  /// Off: the queue stops and every chunk on the server is deleted (the
  /// screen asked first). Throws when the server can't be reached, so the
  /// switch stays on.
  Future<void> turnOff() async {
    final uid = await _uid();
    if (uid == null) return;
    for (final c in await server.list(uid)) {
      await server.delete(c.id);
    }
    await db.settingsDao.setSetting(kHistoryBackupOn, 'false');
    await db.settingsDao.deleteSetting(_kOldEpochs);
    await queue.clear();
    await settleRestore(); // the chunks are gone
    await onLegacyState?.call('backup_off');
  }

  /// Signal P6: true when the old key may go. Backup off: nothing to wait
  /// for (Goals: pre-switch history is lost on a new phone). Backup on: an
  /// upload that empties the queue, with the first upload done.
  Future<bool> legacyKeysSaved() async {
    if (!await isOn()) return true;
    return await upload() &&
        await db.settingsDao.getSetting(kHistoryFirstUploadDone) != null;
  }

  /// On again: a new epoch with everything.
  Future<void> turnOn() async {
    await db.settingsDao.deleteSetting(kHistoryBackupOn);
    final uid = await _uid();
    final s = await slot();
    if (uid != null && s != null) {
      await _saveSlot(uid, BackupSlot(s.pub, _newEpoch(), 0));
      await _requeueEverything();
      unawaited(upload());
    }
  }

  // ── Restore ──────────────────────────────────────────────────────

  /// §6 restore: opens every epoch this key opens, writes the content and
  /// media keys, pins, floors and legacy keys, and keeps the public keys.
  /// Uploads continue in the epoch with the most chunks. Called after the
  /// key backup is open, so the vault wipe that comes with it has happened.
  /// [onProgress] goes from 0 to 1: a third each for downloading the chunks,
  /// opening them and saving what is in them. Uploads stand still meanwhile:
  /// both write the next chunk number.
  Future<HistoryRestoreReport> restore(
    String recoveryKey, {
    void Function(double fraction)? onProgress,
  }) async {
    while (_running != null) {
      await _running;
    }
    final done = Completer<bool>();
    _running = done.future;
    try {
      return await _restore(recoveryKey, onProgress);
    } finally {
      _running = null;
      done.complete(false);
    }
  }

  Future<HistoryRestoreReport> _restore(
    String recoveryKey,
    void Function(double fraction)? onProgress,
  ) async {
    void report(int step, int done, int total) =>
        onProgress?.call((step + (total == 0 ? 1 : done / total)) / 3);
    final uid = await _uid();
    if (uid == null) throw StateError('no signed-in user');
    final d = _crypto.recoveryDerive(recoveryKey, uid);
    final byEpoch = <String, List<BackupChunk>>{};
    final all = await server.list(
      uid,
      onProgress: (done, total) => report(0, done, total),
    );
    for (final c in all) {
      (byEpoch[c.epoch] ??= []).add(c);
    }
    var tried = 0;
    final unopenable = <String, int>{};
    final entries = <Map<String, dynamic>>[];
    String? best;
    var bestNext = 0;
    for (final MapEntry(key: epoch, value: chunks) in byEpoch.entries) {
      var opened = 0;
      for (var i = 0; i < chunks.length; i += 50) {
        final part = chunks.sublist(i, min(i + 50, chunks.length));
        final plain = await _opener(recoveryKey, uid, [
          for (final c in part)
            (base64.decode(c.sealed), chunkAad(uid, c.epoch, c.seq)),
        ]);
        for (final p in plain) {
          if (p == null) continue; // sealed to another key: refused
          opened++;
          try {
            final j = jsonDecode(utf8.decode(p)) as Map<String, dynamic>;
            if (j['v'] != 1) continue;
            entries.addAll((j['entries'] as List).cast<Map<String, dynamic>>());
          } catch (_) {}
        }
        report(1, tried += part.length, all.length);
      }
      if (opened == 0) {
        unopenable[epoch] = chunks.length;
        continue;
      }
      final next = chunks.map((c) => c.seq).reduce(max) + 1;
      if (best == null || chunks.length > byEpoch[best]!.length) {
        best = epoch;
        bestNext = next;
      }
    }
    await db.settingsDao.setSetting(kHistoryRowsDue, '1');
    final written = await _apply(
      entries,
      (done, total) => report(2, done, total),
    );
    await storage.write(
      key: 'id3_reset_pub_$uid',
      value: jsonEncode({'v': 1, 'pub': base64.encode(d.resetPublic)}),
    );
    await _saveSlot(
        uid, BackupSlot(d.xwingPublic, best ?? _newEpoch(), bestNext));
    await db.settingsDao.deleteSetting(kHistoryPausedSetting);
    await settleRestore();
    onProgress?.call(1);
    return HistoryRestoreReport(messages: written, unopenable: unopenable);
  }

  Future<int> _apply(
    List<Map<String, dynamic>> entries,
    void Function(int done, int total) onSaved,
  ) async {
    final msgs = <String, Map<String, dynamic>>{};
    final pins = <String, Map<String, dynamic>>{};
    final floors = <String, Map<String, dynamic>>{};
    final groupKeys = <String, String>{};
    for (final e in entries) {
      switch (e['t']) {
        case 'msg':
          msgs[e['id'] as String] = e;
        case 'pin':
        case 'idpin':
        // Builds 5–8 wrote an identity pin's changed-at over its kind. Every
        // other kind has always been a string.
        case int() || null when e['ik'] is String:
          final u = e['user'] as String;
          final old = pins[u];
          final has = e['ik'] != null, had = old?['ik'] != null;
          // The latest wins, but a pin never loses its identity key: a later
          // entry without one is from a phone that lost the pin.
          if (has != had
              ? has
              : (old?['at'] as int? ?? -1) <= (e['at'] as int? ?? 0)) {
            pins[u] = e;
          }
        case 'floor':
          // A thief's chunks can't lower a floor: take the highest.
          final c = e['chat'] as String;
          if ((floors[c]?['scheme'] as int? ?? -1) < (e['scheme'] as int)) {
            floors[c] = e;
          }
        case 'legacy':
          final v = e['ver'] as int;
          final k = e['k'] as String;
          // Signal P6: 1:1 chat keys come back too, so pre-switch 1:1
          // history reads after the old key is deleted.
          groupKeys[v > 0
              ? 'group_key_${e['chat']}_$v'
              : LegacyCrypto.restoredChatKeySlot(e['chat'] as String, k)] = k;
      }
    }

    await db.transaction(() async {
      for (final (i, e) in msgs.values.indexed) {
        if (i > 0 && i % 100 == 0) onSaved(i, msgs.length);
        final id = e['id'] as String;
        await keys.put(id, base64.decode(e['ck'] as String));
        for (final m in (e['media'] as List? ?? const [])
            .cast<Map<String, dynamic>>()) {
          await keys.putMedia(MediaKey(
            mediaId: m['id'] as String,
            messageId: id,
            key: base64.decode(m['k'] as String),
            fileNonce: m['fn'] == null ? const [] : base64.decode(m['fn']),
            thumbNonce: m['tn'] == null ? null : base64.decode(m['tn']),
            fileSha256: m['h'] as String,
            thumbSha256: m['th'] as String?,
          ));
        }
      }
      await keys.markBackedUp(msgs.keys);
      for (final e in floors.values) {
        await db.chatFloors.raise(
            e['chat'] as String, e['scheme'] as int, e['first_at'] as int);
      }
      // Tombstones already on this phone: a message deleted for everyone or
      // for me keeps no key (history sync's ingest deletes the rest).
      await db.customStatement(
        'DELETE FROM content_keys WHERE message_id IN (SELECT coalesce('
        'record_id, server_id) FROM messages_table WHERE '
        'is_deleted_for_everyone = 1 OR is_deleted_for_me = 1)',
      );
      // Rows this phone already has and gave up on (signed back in, D7): the
      // envelope queue takes them again.
      await db.customUpdate(
        "UPDATE messages_table SET decrypt_state = 'pending', "
        "decrypt_reason = NULL WHERE scheme >= 1 AND decrypt_state = "
        "'key_missing' AND coalesce(record_id, server_id) IN "
        '(SELECT message_id FROM content_keys)',
        updates: {db.messagesTable},
      );
    });

    await _applyPins(pins.values.toList());

    if (groupKeys.isNotEmpty) {
      final have = await storage.readKeyEntries();
      for (final e in groupKeys.entries) {
        if ((have[e.key] ?? '').isEmpty) {
          await storage.write(key: e.key, value: e.value);
        }
      }
      onKeysRestored?.call();
    }
    return msgs.length;
  }

  /// A restored pin is kept where this phone has none; it is verified only
  /// if its key is still the friend's current key (a thief's chunk can't
  /// mark a key verified).
  Future<void> _applyPins(List<Map<String, dynamic>> pins) async {
    if (pins.isEmpty) return;
    final ids = [for (final p in pins) p['user'] as String];
    var current = <String, String>{};
    try {
      current = await serverKeysOf?.call(ids) ?? {};
    } catch (_) {}
    if (current.isEmpty) {
      final rows = await db.customSelect(
        'SELECT id, public_key FROM users_table WHERE id IN '
        '(${List.filled(ids.length, '?').join(',')})',
        variables: [for (final i in ids) Variable.withString(i)],
      ).get();
      current = {
        for (final r in rows)
          r.read<String>('id'): r.read<String?>('public_key') ?? '',
      };
    }
    var identities = <String, String>{};
    if (pins.any((p) => p['ik'] != null)) {
      try {
        identities = await serverIdentitiesOf?.call(ids) ?? {};
      } catch (_) {}
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final p in pins) {
      final user = p['user'] as String;
      final x = p['x'] as String?;
      final ik = p['ik'] as String?;
      if (ik != null && ik.isNotEmpty) {
        await db.customStatement(
          'INSERT OR IGNORE INTO contact_keys (user_id, key, updated_at) '
          'VALUES (?, ?, ?)',
          [user, x ?? '', now], // may be pinned before any old key was seen
        );
        await db.customStatement(
          'UPDATE contact_keys SET identity_key = ?, reset_key = ?, '
          'id_state = ?, id_changed_at = ?, verified = ? WHERE user_id = ? '
          // A key checked in person on this phone since then stays.
          'AND NOT (verified = 1 AND identity_key IS NOT NULL '
          'AND updated_at >= ?)',
          [
            ik,
            p['rk'],
            p['st'],
            p['t'] is int ? p['t'] : p['ca'], // builds 5–8: in `t`
            p['ver'] == true && identities[user] == ik ? 1 : 0,
            user,
            p['at'] as int? ?? 0,
          ],
        );
        continue;
      }
      if (x == null || x.isEmpty) continue;
      final verified = p['ver'] == true && current[user] == x;
      await db.customStatement(
        'INSERT OR IGNORE INTO contact_keys (user_id, key, updated_at) '
        'VALUES (?, ?, ?)',
        [user, x, now],
      );
      await db.customStatement(
        'UPDATE contact_keys SET verified = ? WHERE user_id = ? AND key = ?',
        [verified ? 1 : 0, user, x],
      );
    }
    db.contactKeys.announce(ids);
  }

  /// Deletes epochs a restore couldn't open, after the user agreed.
  Future<void> deleteEpochs(Iterable<String> epochs) async {
    final uid = await _uid();
    if (uid == null) return;
    final drop = epochs.toSet();
    for (final c in await server.list(uid)) {
      if (drop.contains(c.epoch)) await server.delete(c.id);
    }
  }
}

final historyBackupServiceProvider = Provider<HistoryBackupService>((ref) {
  final storage = ref.read(secureStorageProvider);
  final client = ref.read(pocketbaseClientProvider);
  final s = HistoryBackupService(
    db: ref.read(appDatabaseProvider),
    storage: storage,
    device: DeviceKeyStore(storage),
    server: PbBackupServer(client),
    onKeysRestored: () =>
        ref.read(encryptionServiceProvider).clearAllGroupKeyCache(),
    onLegacyState: (state) =>
        ref.read(identityServiceProvider).writeLegacyState(state),
    serverIdentitiesOf: (ids) async => {
      for (final r in await client.pb.collection('key_bundles').getFullList(
          filter: ids.map((i) => 'user = "$i"').join(' || '),
          fields: 'user,identity_key'))
        r.getStringValue('user'): r.getStringValue('identity_key'),
    },
    // The frozen old key (§4): `users.public_key` can be rewritten by its
    // owner, so a restored old pin is checked against `legacy_pub`.
    serverKeysOf: (ids) async => {
      for (final r in await client.pb.collection('key_bundles').getFullList(
          filter: ids.map((i) => 'user = "$i"').join(' || '),
          fields: 'user,legacy_pub'))
        r.getStringValue('user'): r.getStringValue('legacy_pub'),
    },
  );
  ref.onDispose(s.stop);
  return s;
});
