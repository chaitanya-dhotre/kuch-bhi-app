import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Signal P5 (signal-protocol.md §9): the signed chain of a group's
/// membership steps. Pure logic: whether a step is valid depends only on
/// the chain before it and the step itself (R2-M12), so every phone that
/// fetched the same rows reaches the same members.

/// Canonical JSON (§9): keys sorted at every level, no whitespace, so the
/// same step always gives the same bytes.
String canonicalJson(Object? v) {
  if (v is Map) {
    final keys = v.keys.map((k) => k as String).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(v[k])}').join(',')}}';
  }
  if (v is List) return '[${v.map(canonicalJson).join(',')}]';
  return jsonEncode(v);
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// Signature checks the chain needs; [KbCrypto] in the app.
abstract interface class ChainVerifier {
  /// XEdDSA by a libsignal identity key (33 bytes, base64).
  bool xeddsa(String ikB64, List<int> msg, List<int> sig);

  /// Ed25519 by a reset key (32 bytes, base64).
  bool ed25519(String rkB64, List<int> msg, List<int> sig);
}

/// The step kinds of §9.
abstract final class StepKind {
  static const create = 'create';
  static const adopt = 'adopt';
  static const accept = 'accept';
  static const remove = 'remove';
  static const leave = 'leave';
  static const promote = 'promote';
  static const demote = 'demote';
  static const promoteSelf = 'promote_self';
  static const keyUpdate = 'key_update';
}

const stepPrefix = 'kuchbhi-step-v1|';
const offerPrefix = 'kuchbhi-offer-v1|';

/// Offers expire 7 days after they are made (§9 invites).
const offerLifetime = Duration(days: 7);

class ChainMember {
  const ChainMember(this.user, this.ik, this.rk, this.role);
  final String user;
  final String ik; // '' for an adopt-listed member without a key yet
  final String rk;
  final String role; // admin | member

  bool get isAdmin => role == 'admin';
  Map<String, String> get keyRef => {'ik': ik, 'rk': rk, 'user': user};
  ChainMember withRole(String r) => ChainMember(user, ik, rk, r);
  ChainMember withKeys(String i, String r) => ChainMember(user, i, r, role);
}

/// One membership period of [user]: from the step that added them to the
/// step that ended it (the steps' signed `time`, in ms). [fromMs] null = listed in the
/// group's `adopt`: today's `joined_at` starts that period (P5 open items).
class MemberPeriod {
  const MemberPeriod(this.user, this.fromMs, this.toMs);
  final String user;
  final int? fromMs;
  final int? toMs; // null = still a member

  bool covers(int ms) => (fromMs == null || ms >= fromMs!) && (toMs == null || ms < toMs!);
}

/// A step as the server stores it. [body] is the exact signed text.
class ChainRow {
  const ChainRow({
    required this.seq,
    required this.kind,
    required this.signer,
    required this.body,
    required this.sig,
    required this.hash,
  });
  final int seq;
  final String kind;
  final String signer;
  final String body;
  final String sig; // base64
  final String hash; // hex

  /// The row as a phone stored it: kind and signer come from the body.
  static ChainRow? fromStored(int seq, String body, String sig, String hash) {
    try {
      final j = jsonDecode(body) as Map<String, dynamic>;
      return ChainRow(seq: seq, kind: j['kind'] as String,
          signer: (j['signer'] as Map)['user'] as String, body: body, sig: sig, hash: hash);
    } catch (_) {
      return null;
    }
  }
}

/// The members after the last valid step.
class ChainState {
  const ChainState({
    required this.chat,
    this.seq = -1,
    this.head = '',
    this.maxSeq = -1,
    this.members = const {},
    this.usedOffers = const {},
    this.periods = const [],
    this.fork = false,
  });

  final String chat;
  final int seq; // seq of the last valid step, -1 before the first
  final String head; // hash of the last valid step
  final int maxSeq; // highest seq the server holds (skipped ones too)
  final Map<String, ChainMember> members;
  final Set<String> usedOffers;
  final List<MemberPeriod> periods;
  final bool fork;

  bool get hasChain => seq >= 0;
  int get nextSeq => maxSeq + 1;
  bool isMember(String u) => members.containsKey(u);
  bool isAdmin(String u) => members[u]?.isAdmin == true;

  ChainState copy({
    int? seq,
    String? head,
    int? maxSeq,
    Map<String, ChainMember>? members,
    Set<String>? usedOffers,
    List<MemberPeriod>? periods,
    bool? fork,
  }) => ChainState(
    chat: chat,
    seq: seq ?? this.seq,
    head: head ?? this.head,
    maxSeq: maxSeq ?? this.maxSeq,
    members: members ?? this.members,
    usedOffers: usedOffers ?? this.usedOffers,
    periods: periods ?? this.periods,
    fork: fork ?? this.fork,
  );
}

/// What checking a group's rows gave: the state, and each row's status.
class ChainResult {
  const ChainResult(this.state, this.status, this.membersAt);
  final ChainState state;
  final Map<String, String> status; // hash → accepted | skipped | fork

  /// The members right after each accepted step, by its hash: who may send
  /// a message carrying that head, and who may ask for one again (§8).
  final Map<String, Set<String>> membersAt;
}

/// A signed offer (§9, re-check R2-B3): not a step. Travels in
/// `group_invites.offer` as `{"o": <offer>, "sig": <base64>}`, and is copied
/// whole into the `accept` step.
class SignedOffer {
  const SignedOffer(this.offer, this.sig);
  final Map<String, dynamic> offer;
  final String sig;

  String get id => offer['id'] as String;
  String get chat => offer['chat'] as String;
  int get expires => offer['expires'] as int;
  String get adminUser => (offer['admin'] as Map)['user'] as String;
  String get adminIk => (offer['admin'] as Map)['ik'] as String;
  Map<String, dynamic> get invitee => (offer['invitee'] as Map).cast<String, dynamic>();

  Map<String, dynamic> toJson() => {'o': offer, 'sig': sig};
  String encode() => canonicalJson(toJson());

  static SignedOffer? decode(Object? raw) {
    try {
      final j = raw is String ? jsonDecode(raw) : raw;
      if (j is! Map) return null;
      final o = (j['o'] as Map).cast<String, dynamic>();
      if (o['v'] != 1 || o['id'] is! String || o['chat'] is! String || o['expires'] is! int) return null;
      final a = o['admin'] as Map, i = o['invitee'] as Map;
      if (a['ik'] is! String || a['user'] is! String) return null;
      if (i['ik'] is! String || i['rk'] is! String || i['user'] is! String) return null;
      return SignedOffer(o, j['sig'] as String);
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic> body({
    required String id,
    required String chat,
    required int expires,
    required String adminUser,
    required String adminIk,
    required String inviteeUser,
    required String inviteeIk,
    required String inviteeRk,
  }) => {
    'admin': {'ik': adminIk, 'user': adminUser},
    'chat': chat,
    'expires': expires,
    'id': id,
    'invitee': {'ik': inviteeIk, 'rk': inviteeRk, 'user': inviteeUser},
    'v': 1,
  };

  List<int> signedBytes() => utf8.encode('$offerPrefix${canonicalJson(offer)}');
}

/// Step bytes, signature input and hash (§9).
List<int> stepSignedBytes(String body) => utf8.encode('$stepPrefix$body');

String stepHash(String body, List<int> sig) =>
    _hex(Sha256().toSync().hashSync([...utf8.encode(body), ...sig]).bytes);

/// Checks [rows] of [chat] in seq order against the step table (§9) and
/// the failure rules: an invalid step is skipped (its seq stays used), two
/// valid steps at one seq are a fork, after which nothing more is applied.
ChainResult checkChain(String chat, List<ChainRow> rows, ChainVerifier v) {
  final sorted = [...rows]..sort((a, b) => a.seq.compareTo(b.seq));
  var s = ChainState(chat: chat);
  final status = <String, String>{};
  final membersAt = <String, Set<String>>{};
  var i = 0;
  while (i < sorted.length) {
    final seq = sorted[i].seq;
    final group = <ChainRow>[];
    while (i < sorted.length && sorted[i].seq == seq) {
      group.add(sorted[i++]);
    }
    s = s.copy(maxSeq: seq > s.maxSeq ? seq : s.maxSeq);
    if (s.fork) {
      for (final r in group) {
        status[r.hash] = 'skipped';
      }
      continue;
    }
    final valid = <(ChainRow, ChainState)>[];
    for (final r in group) {
      final next = applyStep(s, r, v);
      if (next == null) {
        status[r.hash] = 'skipped';
      } else {
        valid.add((r, next));
      }
    }
    if (valid.length == 1) {
      status[valid.first.$1.hash] = 'accepted';
      s = valid.first.$2.copy(maxSeq: s.maxSeq);
      membersAt[s.head] = s.members.keys.toSet();
    } else if (valid.length > 1) {
      for (final (r, _) in valid) {
        status[r.hash] = 'fork';
      }
      s = s.copy(fork: true);
    }
  }
  return ChainResult(s, status, membersAt);
}

/// The state after [r], or null when [r] is not valid at [s].
ChainState? applyStep(ChainState s, ChainRow r, ChainVerifier v) {
  final Map<String, dynamic> b;
  final List<int> sig;
  try {
    final raw = jsonDecode(r.body);
    if (raw is! Map<String, dynamic>) return null;
    b = raw;
    if (canonicalJson(b) != r.body) return null; // one text per step
    sig = base64.decode(r.sig);
  } catch (_) {
    return null;
  }
  if (b['v'] != 1 || b['chat'] != s.chat || b['seq'] != r.seq || b['kind'] != r.kind) return null;
  if (b['time'] is! int) return null;
  if ((b['prev'] ?? '') != s.head) return null;
  if (stepHash(r.body, sig) != r.hash) return null;
  final signer = b['signer'];
  if (signer is! Map || signer['user'] != r.signer || signer['ik'] is! String || signer['rk'] is! String) {
    return null;
  }
  final sUser = signer['user'] as String, sIk = signer['ik'] as String, sRk = signer['rk'] as String;
  bool signed() => sIk.isNotEmpty && v.xeddsa(sIk, stepSignedBytes(r.body), sig);
  final time = b['time'] as int;
  final ms = time * 1000; // the signer's time: the same on every phone
  final members = Map<String, ChainMember>.of(s.members);
  final periods = [...s.periods];

  void endPeriod(String u) {
    for (var k = periods.length - 1; k >= 0; k--) {
      final p = periods[k];
      if (p.user == u && p.toMs == null) {
        periods[k] = MemberPeriod(u, p.fromMs, ms);
        return;
      }
    }
  }

  ChainState next(Map<String, ChainMember> m, {Set<String>? offers}) => s.copy(
    seq: r.seq,
    head: r.hash,
    members: m,
    periods: periods,
    usedOffers: offers,
  );

  // The signer of every kind but accept and key_update must be a member
  // under the identity key the chain holds (an old key signs nothing).
  bool signerIsMember() => members[sUser]?.ik == sIk && members[sUser]?.rk == sRk;

  ChainMember? subject() {
    final sub = b['subject'];
    if (sub is! Map) return null;
    final m = members[sub['user']];
    if (m == null || m.ik != sub['ik'] || m.rk != sub['rk']) return null;
    return m;
  }

  switch (r.kind) {
    case StepKind.create:
    case StepKind.adopt:
      if (r.seq != 0 || s.hasChain || (b['prev'] ?? '') != '') return null;
      final list = b['members'];
      if (list is! List || list.isEmpty) return null;
      final m = <String, ChainMember>{};
      for (final e in list) {
        if (e is! Map || e['user'] is! String || e['ik'] is! String || e['rk'] is! String) return null;
        final role = e['role'];
        if (role != 'admin' && role != 'member') return null;
        if (m.containsKey(e['user'])) return null;
        m[e['user'] as String] = ChainMember(e['user'] as String, e['ik'] as String, e['rk'] as String, role as String);
      }
      final me = m[sUser];
      if (me == null || me.ik != sIk || me.rk != sRk || !signed()) return null;
      if (r.kind == StepKind.create && (m.length != 1 || !me.isAdmin)) return null;
      for (final u in m.keys) {
        periods.add(MemberPeriod(u, r.kind == StepKind.create ? ms : null, null));
      }
      return next(m);
    case StepKind.accept:
      if (!s.hasChain || members.containsKey(sUser) || !signed()) return null;
      final o = SignedOffer.decode(b['offer']);
      if (o == null || o.chat != s.chat || s.usedOffers.contains(o.id)) return null;
      final admin = members[o.adminUser];
      if (admin == null || !admin.isAdmin || admin.ik != o.adminIk) return null;
      if (!v.xeddsa(o.adminIk, o.signedBytes(), base64.decode(o.sig))) return null;
      final inv = o.invitee;
      if (inv['user'] != sUser || inv['ik'] != sIk || inv['rk'] != sRk) return null;
      if (time > o.expires) return null;
      members[sUser] = ChainMember(sUser, sIk, sRk, 'member');
      periods.add(MemberPeriod(sUser, ms, null));
      return next(members, offers: {...s.usedOffers, o.id});
    case StepKind.remove:
      if (!signerIsMember() || !members[sUser]!.isAdmin || !signed()) return null;
      final sub = subject();
      if (sub == null || sub.user == sUser) return null;
      members.remove(sub.user);
      endPeriod(sub.user);
      return next(members);
    case StepKind.leave:
      if (!signerIsMember() || !signed()) return null;
      members.remove(sUser);
      endPeriod(sUser);
      return next(members);
    case StepKind.promote:
    case StepKind.demote:
      if (!signerIsMember() || !members[sUser]!.isAdmin || !signed()) return null;
      final sub = subject();
      final want = r.kind == StepKind.promote ? 'admin' : 'member';
      if (sub == null || b['role'] != want || sub.role == want) return null;
      members[sub.user] = sub.withRole(want);
      return next(members);
    case StepKind.promoteSelf:
      if (!signerIsMember() || !signed()) return null;
      // No admin remains in the chain. A suspended admin counts here (P5
      // build note): suspension is each phone's view of key_bundles, and a
      // signer-listed exception would let any member claim the admin away.
      if (members.values.any((m) => m.isAdmin)) return null;
      members[sUser] = members[sUser]!.withRole('admin');
      return next(members);
    case StepKind.keyUpdate:
      final cur = members[sUser];
      if (cur == null || !signed()) return null;
      final proof = b['proof'];
      if (proof is! Map || proof['msg'] is! String || proof['sig'] is! String) return null;
      final parts = (proof['msg'] as String).split('|');
      if (parts.length != 8 || parts[0] != 'kuchbhi-id-v1' || parts[2] != sUser) return null;
      final kind = parts[1], prev = parts[3], ik = parts[4], rk = parts[5];
      if (prev != cur.ik || ik != sIk || rk != sRk) return null;
      if (kind == 'reset') {
        if (rk != cur.rk) return null;
      } else if (kind == 'change') {
        if (ik != cur.ik) return null;
      } else {
        return null;
      }
      final List<int> psig;
      try {
        psig = base64.decode(proof['sig'] as String);
      } catch (_) {
        return null;
      }
      if (cur.rk.isEmpty || !v.ed25519(cur.rk, utf8.encode(proof['msg'] as String), psig)) return null;
      members[sUser] = cur.withKeys(sIk, sRk);
      return next(members);
  }
  return null;
}
