import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter/foundation.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/crypto/group_chain.dart';
import '../core/crypto/kb_crypto.dart';
import '../core/network/pocketbase_client.dart';
import '../core/utils/serial_per_key.dart';
import '../data/local/database/app_database.dart';
import '../data/local/database/chain_store.dart';
import '../data/local/database/contact_key_store.dart';
import 'identity_service.dart';

export '../core/crypto/group_chain.dart';

/// One write in a PocketBase batch (§4: a step and its member row together).
class ChainOp {
  const ChainOp.create(this.collection, this.body) : id = null, method = 'create';
  const ChainOp.update(this.collection, String this.id, this.body) : method = 'update';
  const ChainOp.delete(this.collection, String this.id) : body = const {}, method = 'delete';
  final String method;
  final String collection;
  final String? id;
  final Map<String, dynamic> body;
}

/// `chain_steps` and the batch API on the server, so tests use a fake.
abstract interface class ChainServer {
  Future<List<ChainRow>> list(String conversation);

  /// All or nothing (§4). Throws when any write is refused.
  Future<void> batch(List<ChainOp> ops);

  /// A user's `key_bundles` row (identity key, reset key, proof kind).
  Future<Map<String, dynamic>?> bundle(String userId);

  /// Calls [onStep] with the conversation of every new step.
  Future<void Function()> watch(void Function(String conversation) onStep);
}

class PbChainServer implements ChainServer {
  PbChainServer(this._client);
  final PocketBaseClient Function() _client;
  PocketBase get _pb => _client().pb;

  @override
  Future<List<ChainRow>> list(String conversation) async => [
    for (final r in await _pb.collection('chain_steps').getFullList(
      filter: 'conversation="$conversation"',
      sort: 'seq',
      batch: 500,
    ))
      ChainRow(
        seq: r.getIntValue('seq'),
        kind: r.getStringValue('kind'),
        signer: r.getStringValue('signer'),
        body: r.getStringValue('body'),
        sig: r.getStringValue('sig'),
        hash: r.getStringValue('hash'),
      ),
  ];

  @override
  Future<void> batch(List<ChainOp> ops) async {
    final b = _pb.createBatch();
    for (final op in ops) {
      final c = b.collection(op.collection);
      switch (op.method) {
        case 'create':
          c.create(body: op.body);
        case 'update':
          c.update(op.id!, body: op.body);
        default:
          c.delete(op.id!);
      }
    }
    await b.send();
  }

  @override
  Future<Map<String, dynamic>?> bundle(String userId) async {
    try {
      final r = await _pb.collection('key_bundles').getFirstListItem('user="$userId"');
      return r.toJson();
    } on ClientException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<void Function()> watch(void Function(String conversation) onStep) async {
    final cancel = await _pb.collection('chain_steps').subscribe('*', (e) {
      final c = e.record?.getStringValue('conversation');
      if (e.action == 'create' && c != null && c.isNotEmpty) onStep(c);
    });
    return () => unawaited(cancel());
  }
}

/// What this phone knows about one group's chain.
class ChainView {
  const ChainView(this.state, this.membersAt, {this.warnings = const {}, this.noKeys = const {}});
  final ChainState state;
  final Map<String, Set<String>> membersAt;

  /// user → why this phone shows a warning line about them (§9 witness,
  /// member rows with no step).
  final Map<String, String> warnings;

  /// Members who get no keys from this phone (witness differences).
  final Set<String> noKeys;

  bool knows(String hash) => membersAt.containsKey(hash);
}

/// Thrown when an action needs the chain but the group can't use it.
class ChainException implements Exception {
  const ChainException(this.code);
  final String code; // not_admin, not_member, expired, invalid, fork, collision
  @override
  String toString() => 'ChainException($code)';
}

abstract final class ChainWarning {
  static const witnessMembers = 'witness_members';
  static const witnessKey = 'witness_key';
  static const noStep = 'no_step';
}

/// Signal P5 (§9): each group's signed chain. Fetches and checks steps,
/// writes them in one batch with their member rows, makes and checks
/// signed offers, and says who is a member, who is suspended, and who gets
/// keys. One [SerialPerKey] slot per group, so two writes never race here.
class GroupChainService {
  GroupChainService({
    required this.db,
    required this.server,
    required this.identity,
    required Future<String?> Function() myId,
    required bool Function() raised,
    int Function()? now,
  }) : _myId = myId,
       _raised = raised,
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch ~/ 1000);

  final AppDatabase db;
  final ChainServer server;
  final IdentityService identity;
  final Future<String?> Function() _myId;
  final bool Function() _raised;
  final int Function() _now; // unix seconds

  final slots = SerialPerKey();
  final _views = <String, ChainView>{};
  final _changes = StreamController<String>.broadcast();
  void Function()? _unwatch;

  /// Steps newly accepted on this phone, for local system lines (§2).
  Future<void> Function(String conversation, ChainRow row, ChainState before)? onNewStep;

  /// The checked chain moved from [before] to [after] (sender keys, §9).
  /// Awaited inside the sync, so its effects land before the sync returns.
  Future<void> Function(String conversation, ChainState before, ChainState after)? onChainChanged;

  /// A group's chain changed (UI, sender keys).
  Stream<String> get changes => _changes.stream;

  /// The P5 raise (gate ≥ 6) has been seen: steps may be written (§9).
  bool get raised => _raised();

  ChainVerifier get _v => _KbVerifier(identity.crypto);

  Future<bool> hasChain(String conversation) => db.chain.hasChain(conversation);

  // ── Reading ──

  /// The checked chain, from this phone's store (no network).
  Future<ChainView> view(String conversation) async {
    final cached = _views[conversation];
    if (cached != null) return cached;
    final rows = [
      for (final s in await db.chain.steps(conversation))
        ?ChainRow.fromStored(s.seq, s.body, s.sig, s.hash),
    ];
    return _views[conversation] = await _witness(conversation, checkChain(conversation, rows, _v));
  }

  /// Fetches every step from the server, checks them and stores the
  /// result. New accepted steps go to [onNewStep].
  Future<ChainView> sync(String conversation) => slots.run(conversation, () => _sync(conversation));

  Future<ChainView> _sync(String conversation) async {
    final before = await view(conversation);
    final rows = await server.list(conversation);
    final r = checkChain(conversation, rows, _v);
    await db.chain.replaceAll(conversation, [
      for (final row in rows)
        StoredStep(
          conversation: conversation,
          seq: row.seq,
          hash: row.hash,
          kind: row.kind,
          body: row.body,
          sig: row.sig,
          status: r.status[row.hash] ?? 'skipped',
        ),
    ]);
    final v = _views[conversation] = await _witness(conversation, r);
    if (r.state.head != before.state.head || r.state.fork != before.state.fork) {
      var s = before.state;
      for (final row in rows) {
        if (r.status[row.hash] != 'accepted' || before.knows(row.hash)) continue;
        try {
          await onNewStep?.call(conversation, row, s);
        } catch (e) {
          debugPrint('[Chain] line for ${row.kind} failed: $e');
        }
        s = applyStep(s, row, _v) ?? s;
      }
      try {
        await onChainChanged?.call(conversation, before.state, r.state);
      } catch (e) {
        debugPrint('[Chain] chain change handler failed: $e');
      }
      _changes.add(conversation);
    }
    return v;
  }

  /// §9 witness for an `adopt`, and member rows with no valid step: a
  /// warning line naming the person, and no keys from this phone.
  Future<ChainView> _witness(String conversation, ChainResult r) async {
    final warnings = <String, String>{};
    final noKeys = <String>{};
    if (r.state.hasChain) {
      final rows = await db.conversationsDao.getMembersForConversation(conversation);
      final local = {for (final m in rows) if (m.role != 'left') m.userId};
      for (final u in local) {
        if (!r.state.isMember(u)) warnings[u] = ChainWarning.noStep;
      }
      final first = await db.chain.steps(conversation);
      final adopt = first.where((s) => s.seq == 0 && s.status == 'accepted' && s.kind == StepKind.adopt);
      if (adopt.isNotEmpty) {
        final listed = <String, String>{};
        for (final m in (jsonDecode(adopt.first.body)['members'] as List)) {
          listed[m['user'] as String] = m['ik'] as String;
        }
        for (final u in listed.keys) {
          if (!local.contains(u) && r.state.isMember(u)) {
            // Listed, still a member, but not in this phone's own list.
            warnings[u] = ChainWarning.witnessMembers;
            noKeys.add(u);
            continue;
          }
          final pin = await db.contactKeys.pinnedIdentity(u);
          if (pin != null && pin.identityKey != listed[u] && r.state.members[u]?.ik == listed[u]) {
            warnings[u] = ChainWarning.witnessKey;
            noKeys.add(u);
          }
        }
      }
    }
    return ChainView(r.state, r.membersAt, warnings: warnings, noKeys: noKeys);
  }

  /// Who is suspended (D-7b): a member whose `key_bundles` row shows a
  /// `forced` identity change that this phone hasn't verified. A `forced`
  /// change of the reset key alone suspends no one (R2-M10).
  Future<bool> suspended(String user, String chainIk) async {
    final pin = await db.contactKeys.get(user);
    if (pin != null && pin.idState == IdState.unconfirmed) return true;
    if (pin != null && pin.hasIdentity) return pin.identityKey != chainIk && pin.idState != IdState.pinned;
    final b = identity.bundleOf(user) ?? await _bundle(user);
    if (b == null) return false;
    return b['proof_kind'] == 'forced' && (b['identity_key'] ?? '') != chainIk;
  }

  Future<Map<String, dynamic>?> _bundle(String user) async {
    try {
      return await server.bundle(user);
    } catch (_) {
      return null;
    }
  }

  Future<bool> _deleted(String user) async {
    final r = await db.customSelect(
      'SELECT deleted_at FROM users_table WHERE id = ?',
      variables: [Variable.withString(user)],
    ).getSingleOrNull();
    return r?.data['deleted_at'] != null;
  }

  /// Members as this phone counts them: the chain's, less accounts deleted
  /// from the web page (`deleted_at` counts as a leave, §4).
  Future<Map<String, ChainMember>> members(String conversation) async {
    final v = await view(conversation);
    return {
      for (final e in v.state.members.entries)
        if (!await _deleted(e.key)) e.key: e.value,
    };
  }

  /// Who gets this phone's keys in [conversation]: current members less
  /// this phone, the suspended and the witness-flagged.
  Future<Map<String, ChainMember>> recipients(String conversation) async {
    final me = await _myId();
    final v = await view(conversation);
    return {
      for (final e in (await members(conversation)).entries)
        if (e.key != me && !v.noKeys.contains(e.key) && !await suspended(e.key, e.value.ik)) e.key: e.value,
    };
  }

  /// Membership periods of [user] (visibility, §9): empty for a group with
  /// no chain, where today's `joined_at` still applies.
  Future<List<MemberPeriod>> periods(String conversation, String user) async =>
      [for (final p in (await view(conversation)).state.periods) if (p.user == user) p];

  // ── Writing ──

  Future<({OwnIdentity id, String uid, String rk})> _me() async {
    final uid = await _myId();
    final id = await identity.own();
    final rk = await identity.resetPub();
    if (uid == null || id == null || rk == null) throw const ChainException('no_identity');
    return (id: id, uid: uid, rk: rk);
  }

  Map<String, String> _ref(({OwnIdentity id, String uid, String rk}) me) =>
      {'ik': me.id.publicKey, 'rk': me.rk, 'user': me.uid};

  ChainRow _sign(OwnIdentity id, String uid, String conversation, ChainState s, String kind,
      Map<String, Object?> extra, Map<String, String> signer, {int? seq}) {
    final body = canonicalJson({
      'chat': conversation,
      'kind': kind,
      'prev': s.head,
      'seq': seq ?? s.nextSeq,
      'signer': signer,
      'time': _now(),
      'v': 1,
      ...extra,
    });
    final sig = identity.crypto.xeddsaSign(id.pair.bytes, stepSignedBytes(body));
    return ChainRow(seq: seq ?? s.nextSeq, kind: kind, signer: uid, body: body,
        sig: base64.encode(sig), hash: stepHash(body, sig));
  }

  ChainOp _stepOp(String conversation, ChainRow r) => ChainOp.create('chain_steps', {
    'conversation': conversation,
    'seq': r.seq,
    'kind': r.kind,
    'signer': r.signer,
    'body': r.body,
    'sig': r.sig,
    'hash': r.hash,
  });

  /// Signs and writes one step with [before] and [after] writes in the same
  /// batch. A refused batch whose seq another step took is signed again at
  /// the next seq (§9 collision), except `create` and `adopt`.
  Future<ChainRow> _write(String conversation, String kind, Map<String, Object?> extra,
      {List<ChainOp> before = const [], List<ChainOp> after = const [],
      bool Function(ChainState)? stillValid}) async {
    if (!raised) throw const ChainException('not_raised');
    final me = await _me();
    for (var attempt = 0; attempt < 5; attempt++) {
      final v = await _sync(conversation);
      final s = v.state;
      if (s.fork) throw const ChainException('fork');
      if (stillValid != null && !stillValid(s)) throw const ChainException('invalid');
      final first = kind == StepKind.create || kind == StepKind.adopt;
      if (first && s.hasChain) throw const ChainException('collision');
      final row = _sign(me.id, me.uid, conversation, s, kind, extra, _ref(me), seq: first ? 0 : null);
      if (applyStep(s, row, _v) == null) throw const ChainException('invalid');
      try {
        await server.batch([...before, _stepOp(conversation, row), ...after]);
        await _sync(conversation);
        return row;
      } catch (e) {
        final now = await server.list(conversation);
        final taken = now.any((r) => r.seq == row.seq && r.hash != row.hash);
        if (!taken) rethrow;
        if (first) {
          await _sync(conversation);
          throw const ChainException('collision'); // an adopt is never re-signed later
        }
        debugPrint('[Chain] seq ${row.seq} taken in $conversation, signing again');
      }
    }
    throw const ChainException('collision');
  }

  /// A new group's first step, after its conversation row exists: the
  /// creator's member row, then the `create` step (the step's create rule
  /// needs the member row first).
  Future<void> create(String conversation) => slots.run(conversation, () async {
    final me = await _me();
    await _write(conversation, StepKind.create, {
      'members': [{..._ref(me), 'role': 'admin'}],
    }, before: [
      ChainOp.create('conversation_members', {
        'conversation_id': conversation,
        'user_id': me.uid,
        'role': 'admin',
      }),
    ]);
  });

  /// The first step of a group that existed before P5 (D-17): today's
  /// members with the keys the server has for them. Witnesses check it.
  Future<bool> adopt(String conversation) => slots.run(conversation, () async {
    if (await db.chain.hasChain(conversation)) return false;
    final me = await _me();
    final rows = await db.conversationsDao.getMembersForConversation(conversation);
    final list = <Map<String, String>>[];
    for (final m in rows) {
      if (m.role == 'left') continue;
      if (m.userId == me.uid) {
        list.add({..._ref(me), 'role': m.role == 'admin' ? 'admin' : 'member'});
        continue;
      }
      final b = await _bundle(m.userId);
      list.add({
        'ik': (b?['identity_key'] as String?) ?? '',
        'rk': (b?['reset_key'] as String?) ?? '',
        'role': m.role == 'admin' ? 'admin' : 'member',
        'user': m.userId,
      });
    }
    if (!list.any((m) => m['user'] == me.uid)) throw const ChainException('not_member');
    try {
      await _write(conversation, StepKind.adopt, {'members': list});
      return true;
    } on ChainException catch (e) {
      if (e.code == 'collision') return false; // the other phone's adopt stands
      rethrow;
    }
  });

  /// §9 invites: a signed offer for [invitee], with the keys their
  /// `key_bundles` row shows (checked against this phone's pin where there
  /// is one). An admin of a group with no chain writes its `adopt` first.
  Future<String> makeOffer(String conversation, String invitee) async {
    if (!await db.chain.hasChain(conversation)) await adopt(conversation);
    final v = await sync(conversation);
    final me = await _me();
    if (!v.state.isAdmin(me.uid) || v.state.members[me.uid]!.ik != me.id.publicKey) {
      throw const ChainException('not_admin');
    }
    final b = await server.bundle(invitee);
    final ik = (b?['identity_key'] as String?) ?? '';
    final rk = (b?['reset_key'] as String?) ?? '';
    if (ik.isEmpty || rk.isEmpty) throw const ChainException('no_bundle');
    final pin = await db.contactKeys.pinnedIdentity(invitee);
    if (pin != null && (pin.identityKey != ik || pin.idState != IdState.pinned)) {
      throw const ChainException('key_unconfirmed');
    }
    final rnd = Random.secure();
    final id = List.generate(16, (_) => rnd.nextInt(256)).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    final o = SignedOffer.body(
      id: id,
      chat: conversation,
      expires: _now() + offerLifetime.inSeconds,
      adminUser: me.uid,
      adminIk: me.id.publicKey,
      inviteeUser: invitee,
      inviteeIk: ik,
      inviteeRk: rk,
    );
    final sig = identity.crypto.xeddsaSign(me.id.pair.bytes, SignedOffer(o, '').signedBytes());
    return SignedOffer(o, base64.encode(sig)).encode();
  }

  /// Whether [offer] would be accepted now: `null` when it would, otherwise
  /// `expired` or `invalid` ("Invite expired" / "Invite no longer valid").
  Future<String?> checkOffer(String conversation, String? offer) async {
    final o = SignedOffer.decode(offer);
    if (o == null || o.chat != conversation) return 'invalid';
    if (_now() > o.expires) return 'expired';
    final me = await _myId();
    if (o.invitee['user'] != me) return 'invalid';
    final s = (await view(conversation)).state;
    final admin = s.members[o.adminUser];
    if (admin == null || !admin.isAdmin || admin.ik != o.adminIk || s.usedOffers.contains(o.id)) {
      return 'invalid';
    }
    if (!_v.xeddsa(o.adminIk, o.signedBytes(), base64.decode(o.sig))) return 'invalid';
    return null;
  }

  /// §9 accept: in one batch and in this order, the `accept` step with the
  /// offer embedded, this phone's member row, and the invite's status.
  Future<void> accept(String conversation, String inviteId, String offer) =>
      slots.run(conversation, () async {
        await _sync(conversation);
        final bad = await checkOffer(conversation, offer);
        if (bad != null) throw ChainException(bad);
        final me = await _me();
        final o = SignedOffer.decode(offer)!;
        if (o.invitee['ik'] != me.id.publicKey || o.invitee['rk'] != me.rk) {
          throw const ChainException('invalid'); // made for this account's older keys
        }
        await _write(conversation, StepKind.accept, {'offer': o.toJson()}, after: [
          ChainOp.create('conversation_members', {
            'conversation_id': conversation,
            'user_id': me.uid,
            'role': 'member',
          }),
          ChainOp.update('group_invites', inviteId, {'status': 'accepted'}),
        ]);
      });

  /// An admin removes [user]: the step, then the member row ([rowIds]).
  Future<void> remove(String conversation, String user, List<String> rowIds) =>
      slots.run(conversation, () async {
        final m = (await view(conversation)).state.members[user];
        if (m == null) throw const ChainException('not_member');
        await _write(conversation, StepKind.remove, {'subject': m.keyRef},
            after: [for (final id in rowIds) ChainOp.delete('conversation_members', id)]);
      });

  /// This phone leaves: the step, then its member row.
  Future<void> leave(String conversation, String rowId) => slots.run(conversation, () async {
    await _write(conversation, StepKind.leave, {},
        after: [ChainOp.delete('conversation_members', rowId)]);
  });

  /// Promote or demote [user] ([role] `admin` or `member`).
  Future<void> setRole(String conversation, String user, String role, String rowId) =>
      slots.run(conversation, () async {
        final m = (await view(conversation)).state.members[user];
        if (m == null) throw const ChainException('not_member');
        await _write(conversation, role == 'admin' ? StepKind.promote : StepKind.demote,
            {'role': role, 'subject': m.keyRef},
            after: [ChainOp.update('conversation_members', rowId, {'role': role})]);
      });

  /// No admin remains: this member becomes one.
  Future<void> promoteSelf(String conversation, String rowId) => slots.run(conversation, () async {
    await _write(conversation, StepKind.promoteSelf, {},
        after: [ChainOp.update('conversation_members', rowId, {'role': 'admin'})]);
  });

  /// Right after this phone's own `reset` or `change` (§8): a `key_update`
  /// in each group with a chain, carrying the publish and its proof.
  Future<void> keyUpdates() async {
    if (!raised) return;
    final me = await _me();
    final row = await server.bundle(me.uid);
    final kind = row?['proof_kind'];
    if (row == null || (kind != 'reset' && kind != 'change')) return;
    final proof = {'msg': row['proof_msg'] as String, 'sig': row['proof'] as String};
    final convs = await db.customSelect(
      "SELECT DISTINCT conversation FROM chain_steps WHERE status = 'accepted'",
    ).get();
    for (final c in convs) {
      final conversation = c.read<String>('conversation');
      final m = (await view(conversation)).state.members[me.uid];
      if (m == null || (m.ik == me.id.publicKey && m.rk == me.rk)) continue;
      try {
        await slots.run(conversation, () => _write(conversation, StepKind.keyUpdate, {'proof': proof}));
      } catch (e) {
        debugPrint('[Chain] key_update in $conversation failed: $e');
      }
    }
  }

  /// D-14: before the account is deleted, a signed `leave` in each group
  /// with a chain where this phone is a member. Best effort: a group it
  /// can't leave this way still sees the deleted account as gone
  /// (`deleted_at`, §4).
  Future<void> leaveAll() async {
    if (!raised) return;
    final me = await _myId();
    if (me == null) return;
    final convs = await db.customSelect(
      "SELECT DISTINCT conversation FROM chain_steps WHERE status = 'accepted'",
    ).get();
    for (final c in convs) {
      final conversation = c.read<String>('conversation');
      try {
        if (!(await view(conversation)).state.isMember(me)) continue;
        final rows = await db.conversationsDao.getMembersForConversation(conversation);
        final mine = rows.where((m) => m.userId == me && m.role != 'left').firstOrNull;
        if (mine == null) continue;
        await leave(conversation, mine.id);
      } catch (e) {
        debugPrint('[Chain] leave before deletion failed: $e');
      }
    }
  }

  /// Fetch each chain this phone holds, and follow new steps live.
  Future<void> watch() async {
    _unwatch?.call();
    try {
      _unwatch = await server.watch((c) => unawaited(sync(c).catchError((Object e) {
        debugPrint('[Chain] sync after a new step failed: $e');
        return _views[c]!;
      })));
    } catch (e) {
      debugPrint('[Chain] subscribe failed: $e');
    }
  }

  void stop() {
    _unwatch?.call();
    _unwatch = null;
    _views.clear();
  }

  /// "Copy diagnostics": counts and 8-character hash prefixes only.
  Future<String> diagnostics(String conversation) async {
    final steps = await db.chain.steps(conversation);
    return [
      for (final s in steps) '${s.seq} ${s.kind} ${s.status} ${s.hash.substring(0, min(8, s.hash.length))}',
    ].join('\n');
  }
}

class _KbVerifier implements ChainVerifier {
  _KbVerifier(this.c);
  final KbCrypto c;
  @override
  bool xeddsa(String ik, List<int> msg, List<int> sig) {
    try {
      return c.xeddsaVerify(base64.decode(ik), msg, sig);
    } catch (_) {
      return false;
    }
  }

  @override
  bool ed25519(String rk, List<int> msg, List<int> sig) {
    try {
      return c.resetVerify(base64.decode(rk), msg, sig);
    } catch (_) {
      return false;
    }
  }
}
