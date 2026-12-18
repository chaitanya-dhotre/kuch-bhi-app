import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../core/decrypt/device_key_store.dart';
import 'app_database.dart';

/// One attachment's key material (signal-protocol.md §2 "Media"): the file
/// key and the two nonces it was encrypted under, so a retry uploads the
/// same bytes, plus the SHA-256 of the uploaded file and thumbnail.
class MediaKey {
  const MediaKey({
    required this.mediaId,
    required this.messageId,
    required this.key,
    required this.fileNonce,
    this.thumbNonce,
    required this.fileSha256,
    this.thumbSha256,
  });

  final String mediaId;
  final String messageId;
  final List<int> key;
  final List<int> fileNonce;
  final List<int>? thumbNonce;
  final String fileSha256;
  final String? thumbSha256;
}

/// Per-message content keys and per-attachment media keys (signal P1,
/// schema v18). Raw SQL like [ContactKeyStore]: drift_dev can't run here.
/// Every value is sealed with the device key ([DeviceKeyStore.seal]), so a
/// copy of the database alone opens nothing. Main isolate only.
class ContentKeyStore {
  ContentKeyStore(this._db, this._device);

  final AppDatabase _db;
  final DeviceKeyStore _device;

  /// Run each in `onCreate` and in the 17 → 18 upgrade.
  static const createSql = [
    'CREATE TABLE IF NOT EXISTS content_keys (message_id TEXT PRIMARY KEY, '
        'sealed BLOB NOT NULL, backed_up INTEGER NOT NULL DEFAULT 0, '
        'created_at INTEGER NOT NULL)',
    'CREATE TABLE IF NOT EXISTS media_keys (media_id TEXT PRIMARY KEY, '
        'message_id TEXT NOT NULL, sealed BLOB NOT NULL, '
        'file_sha256 TEXT NOT NULL, thumb_sha256 TEXT)',
    'CREATE INDEX IF NOT EXISTS media_keys_message ON media_keys(message_id)',
  ];

  /// Stores [key] for [messageId], replacing any earlier one.
  Future<void> put(String messageId, List<int> key) async {
    final sealed = await _device.seal(key);
    await _db.customStatement(
      'INSERT OR REPLACE INTO content_keys (message_id, sealed, backed_up, '
      'created_at) VALUES (?, ?, 0, ?)',
      [messageId, sealed, DateTime.now().millisecondsSinceEpoch],
    );
  }

  Future<bool> has(String messageId) async =>
      (await _db
          .customSelect('SELECT 1 FROM content_keys WHERE message_id = ?',
              variables: [Variable.withString(messageId)])
          .getSingleOrNull()) !=
      null;

  /// The content key, or null when there is none or it no longer opens.
  Future<List<int>?> get(String messageId) async =>
      (await getMany([messageId]))[messageId];

  /// Batch read for the decrypt pass. An id with no row is absent from the
  /// map; an id whose sealed key doesn't open maps to null (content_key_lost).
  Future<Map<String, List<int>?>> getMany(Iterable<String> ids) async {
    final out = <String, List<int>?>{};
    final list = ids.toSet().toList();
    for (var i = 0; i < list.length; i += 500) {
      final chunk = list.sublist(i, (i + 500).clamp(0, list.length));
      final rows = await _db.customSelect(
        'SELECT message_id, sealed FROM content_keys WHERE message_id IN '
        '(${List.filled(chunk.length, '?').join(',')})',
        variables: [for (final id in chunk) Variable.withString(id)],
      ).get();
      for (final r in rows) {
        out[r.read<String>('message_id')] =
            await _device.open(r.read<Uint8List>('sealed'));
      }
    }
    return out;
  }

  /// Deletes the message's content key and its media keys (forward secrecy,
  /// §3 "Deleting keys"). Callers run it inside their row transaction.
  Future<void> deleteForMessage(String messageId) async {
    await _db.customStatement(
        'DELETE FROM content_keys WHERE message_id = ?', [messageId]);
    await _db.customStatement(
        'DELETE FROM media_keys WHERE message_id = ?', [messageId]);
  }

  Future<void> markBackedUp(Iterable<String> messageIds) async {
    for (final id in messageIds) {
      await _db.customStatement(
          'UPDATE content_keys SET backed_up = 1 WHERE message_id = ?', [id]);
    }
  }

  Future<void> putMedia(MediaKey m) async {
    final sealed = await _device.seal(utf8.encode(jsonEncode({
      'k': base64.encode(m.key),
      'fn': base64.encode(m.fileNonce),
      if (m.thumbNonce != null) 'tn': base64.encode(m.thumbNonce!),
    })));
    await _db.customStatement(
      'INSERT OR REPLACE INTO media_keys (media_id, message_id, sealed, '
      'file_sha256, thumb_sha256) VALUES (?, ?, ?, ?, ?)',
      [m.mediaId, m.messageId, sealed, m.fileSha256, m.thumbSha256],
    );
  }

  Future<MediaKey?> getMedia(String mediaId) async {
    final r = await _db.customSelect('SELECT * FROM media_keys WHERE media_id = ?',
        variables: [Variable.withString(mediaId)]).getSingleOrNull();
    return r == null ? null : _media(r);
  }

  Future<List<MediaKey>> mediaForMessage(String messageId) async {
    final rows = await _db.customSelect(
        'SELECT * FROM media_keys WHERE message_id = ?',
        variables: [Variable.withString(messageId)]).get();
    final out = <MediaKey>[];
    for (final r in rows) {
      final m = await _media(r);
      if (m != null) out.add(m);
    }
    return out;
  }

  Future<MediaKey?> _media(QueryRow r) async {
    final open = await _device.open(r.read<Uint8List>('sealed'));
    if (open == null) return null;
    final j = jsonDecode(utf8.decode(open)) as Map<String, dynamic>;
    return MediaKey(
      mediaId: r.read<String>('media_id'),
      messageId: r.read<String>('message_id'),
      key: base64.decode(j['k'] as String),
      fileNonce: base64.decode(j['fn'] as String),
      thumbNonce: j['tn'] == null ? null : base64.decode(j['tn'] as String),
      fileSha256: r.read<String>('file_sha256'),
      thumbSha256: r.read<String?>('thumb_sha256'),
    );
  }
}
