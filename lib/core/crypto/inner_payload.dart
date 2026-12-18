import 'dart:convert';

/// One attachment in payload v1: its `message_media` id, file key, and the
/// hex SHA-256 of the uploaded file and thumbnail (signal-protocol.md §2).
class PayloadMedia {
  const PayloadMedia({
    required this.id,
    required this.key,
    required this.fileSha256,
    this.thumbSha256,
  });

  final String id;
  final List<int> key;
  final String fileSha256;
  final String? thumbSha256;
}

/// The group chain head carried in group payloads (P5 fills it).
class PayloadHead {
  const PayloadHead(this.seq, this.hash);
  final int seq;
  final String hash;
}

/// Payload v1 (signal-protocol.md §2 "Formats"): UTF-8 JSON inside every
/// envelope, the same for every scheme. Fixed once P1 ships.
class InnerPayload {
  const InnerPayload({
    required this.id,
    required this.chat,
    required this.contentKey,
    this.media = const [],
    this.head,
  });

  final String id;
  final String chat;
  final List<int> contentKey;
  final List<PayloadMedia> media;
  final PayloadHead? head;

  /// Canonical encoding: fields in the documented order, `media` and
  /// `head` left out when empty.
  List<int> encode() => utf8.encode(jsonEncode({
        'v': 1,
        'id': id,
        'chat': chat,
        'ck': base64.encode(contentKey),
        if (media.isNotEmpty)
          'media': [
            for (final m in media)
              {
                'id': m.id,
                'k': base64.encode(m.key),
                'h': m.fileSha256,
                if (m.thumbSha256 != null) 'th': m.thumbSha256,
              },
          ],
        if (head != null) 'head': {'seq': head!.seq, 'hash': head!.hash},
      }));

  /// Decodes and checks a payload against the row it arrived on. Throws
  /// [FormatException] for an unknown `v`, a key that isn't 32 bytes, an
  /// `id` or `chat` that differs from the row (so the server can't move an
  /// envelope onto a decoy row), or a field of the wrong type.
  static InnerPayload decode(
    List<int> bytes, {
    required String expectId,
    required String expectChat,
  }) {
    final Object? raw;
    try {
      raw = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      throw const FormatException('payload is not JSON');
    }
    if (raw is! Map<String, dynamic>) {
      throw const FormatException('payload is not an object');
    }
    if (raw['v'] != 1) throw const FormatException('unknown payload version');
    final id = _str(raw, 'id');
    final chat = _str(raw, 'chat');
    if (id != expectId) throw const FormatException('payload id mismatch');
    if (chat != expectChat) {
      throw const FormatException('payload chat mismatch');
    }
    final ck = _key(raw['ck']);
    final media = <PayloadMedia>[];
    final rawMedia = raw['media'];
    if (rawMedia != null) {
      if (rawMedia is! List) throw const FormatException('media not a list');
      for (final m in rawMedia) {
        if (m is! Map<String, dynamic>) {
          throw const FormatException('media item not an object');
        }
        final th = m['th'];
        if (th != null && th is! String) {
          throw const FormatException('th not a string');
        }
        media.add(PayloadMedia(
          id: _str(m, 'id'),
          key: _key(m['k']),
          fileSha256: _str(m, 'h'),
          thumbSha256: th as String?,
        ));
      }
    }
    PayloadHead? head;
    final rawHead = raw['head'];
    if (rawHead != null) {
      if (rawHead is! Map<String, dynamic> ||
          rawHead['seq'] is! int ||
          rawHead['hash'] is! String) {
        throw const FormatException('bad head');
      }
      head = PayloadHead(rawHead['seq'] as int, rawHead['hash'] as String);
    }
    return InnerPayload(
        id: id, chat: chat, contentKey: ck, media: media, head: head);
  }

  static String _str(Map<String, dynamic> m, String k) {
    final v = m[k];
    if (v is! String || v.isEmpty) throw FormatException('$k not a string');
    return v;
  }

  static List<int> _key(Object? v) {
    if (v is! String) throw const FormatException('key not a string');
    final List<int> bytes;
    try {
      bytes = base64.decode(v);
    } catch (_) {
      throw const FormatException('key not base64');
    }
    if (bytes.length != 32) throw const FormatException('key not 32 bytes');
    return bytes;
  }
}
